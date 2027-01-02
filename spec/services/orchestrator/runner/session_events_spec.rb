require "rails_helper"
require "tmpdir"

# The normalized event model (docs/session-events.md) on recorded claude and
# codex streams, its paging, and the transcript lines rendered from it.
RSpec.describe Orchestrator::Runner::SessionEvents do
  let(:fixtures) { Rails.root.join("spec/fixtures/session_events") }
  let(:dir) { Dir.mktmpdir("session-events") }

  def events_of(*names, from: 0)
    described_class.read(names.map { |name| fixtures.join("#{name}.jsonl").to_s }, from:, launches: false).fetch("events")
  end

  def plain(events) = events.map { |event| described_class.public_event(event) }

  it "normalizes a claude stream: text, a call and its result by id, thinking, input, turn end and exit" do
    events = events_of("claude")

    expect(plain(events).map { |e| e.values_at("seq", "kind") }.first(4)).to eq([ [ 0, "input" ], [ 1, "status" ], [ 2, "message" ], [ 3, "tool_call" ] ])
    expect(events[0]).to include("at" => "2027-01-01T10:00:00Z", "text" => "Fix the failing spec.\nGo.")
    expect(events[1]).to include("state" => "session", "model" => "claude-haiku-4-5", "session" => "sess-1")
    expect(events[3]).to include("id" => "toolu_1", "name" => "Read", "input" => { "file_path" => "spec/a_spec.rb" })
    expect(events[4]).to include("kind" => "tool_result", "id" => "toolu_1", "ok" => true, "text" => "describe A do\nend")
    expect(events[5]).to include("kind" => "thinking", "text" => "hmm")
    expect(events[7]).to include("kind" => "tool_result", "id" => "toolu_2", "ok" => false, "text" => "1 failure")
    expect(events[9]).to include("state" => "turn_end", "result" => "success", "cost" => 0.0123,
      "usage" => { "input" => 10, "output" => 20, "cached" => 5, "created" => 7 })
    expect(events[10]).to include("kind" => "note", "topic" => "raw", "text" => "this is not json")
    expect(events.last).to include("kind" => "status", "state" => "exit", "code" => 0)
    expect(events.map { |e| e["seq"] }).to eq((0...events.size).to_a)
  end

  it "normalizes a codex stream: items, a shell call with its result, file changes, turn end and failure" do
    events = events_of("codex")
    by_kind = events.group_by { |e| e["kind"] }

    expect(events[1]).to include("state" => "session", "session" => "thr-1")
    expect(by_kind.fetch("thinking").first).to include("text" => "Plan the doc")
    shell, ok = events.select { |e| e["id"] == "i1" }
    expect(shell).to include("kind" => "tool_call", "name" => "command_execution", "input" => { "command" => "ls docs" })
    expect(ok).to include("kind" => "tool_result", "ok" => true, "text" => "a.md\nb.md\n", "code" => 0)
    expect(events.find { |e| e["kind"] == "tool_result" && e["id"] == "i2" }).to include("ok" => false)
    expect(events.find { |e| e["name"] == "file_change" }["input"]["changes"].map { |c| c["path"] }).to eq(%w[docs/c.md docs/a.md])
    expect(events.find { |e| e["name"] == "paneyard.report_idle" }).to include("input" => { "status" => "done" })
    expect(events.find { |e| e["kind"] == "status" && e["usage"] }).to include("state" => "turn_end", "usage" => { "input" => 100, "output" => 30, "cached" => 40 })
    expect(events.find { |e| e["code"] == 0 && e["state"] == "turn_end" }).to be_present
    expect(events.find { |e| e["topic"] == "turn.failed" }).to include("kind" => "note", "text" => "rate limited")
  end

  it "opens each launch attempt with a launch status, earlier attempts first" do
    events = described_class.read([ fixtures.join("attempt1.jsonl").to_s, fixtures.join("codex.jsonl").to_s ], from: 0).fetch("events")

    launches = events.select { |e| e["state"] == "launch" }
    expect(launches.map { |e| [ e["seq"], e["attempt"] ] }).to eq([ [ 0, 1 ], [ 4, 2 ] ])
    expect(launches.first["at"]).to eq("2027-01-01T09:00:00Z")
    expect(events[1]).to include("kind" => "input", "text" => "Resume")
  end

  describe "caps" do
    def stream(*lines) = File.join(dir, "events.jsonl").tap { |path| File.write(path, lines.map { |l| "#{JSON.generate(l)}\n" }.join) }

    it "says clipped, with the full size, for a text, a tool input, a tool result and a recorded input" do
      big = "x" * 20_000
      path = stream(
        { "type" => "assistant", "message" => { "content" => [ { "type" => "text", "text" => big },
          { "type" => "tool_use", "id" => "t", "name" => "Write", "input" => { "content" => big } } ] } },
        { "type" => "user", "message" => { "content" => [ { "type" => "tool_result", "tool_use_id" => "t", "content" => big } ] } },
        { "type" => "paneyard_input", "at" => "2027-01-01T00:00:00Z", "chars" => 9_000, "text" => "y" * 4_000 }
      )
      message, call, result, input = described_class.read([ path ], from: 0, launches: false).fetch("events")

      expect(message).to include("clipped" => { "text" => 20_000 })
      expect(message["text"].length).to eq(described_class::FIELD_CHARS)
      expect(call["clipped"]).to eq("input" => { "content" => big }.to_json.length)
      expect(call["input"]).to be_a(String).and(start_with('{"content":"xxx'))
      expect(result).to include("ok" => true, "clipped" => { "text" => 20_000 })
      expect(input["clipped"]).to eq("text" => 9_000)
      expect(described_class.lines(described_class.collect([ path ], launches: false)).map(&:length).max).to be <= 4_010 # prompts were never cut in lines
    end

    it "answers at most EVENTS_PER_READ events, or READ_CHARS of them, and always makes progress" do
      path = stream(*Array.new(650) { |i| { "type" => "assistant", "message" => { "content" => [ { "type" => "text", "text" => "m#{i}" } ] } } })
      first = described_class.read([ path ], from: 0, launches: false)
      expect(first.values_at("from", "next")).to eq([ 0, 500 ])
      expect(described_class.read([ path ], from: 500, launches: false).values_at("next")).to eq([ 650 ])

      path = stream(*Array.new(30) { |i| { "type" => "assistant", "message" => { "content" => [ { "type" => "text", "text" => "z" * 7_000 + i.to_s } ] } } })
      read = described_class.read([ path ], from: 0, launches: false)
      expect(read["events"].size).to be_between(25, 29)
      expect(read["next"]).to eq(read["events"].size)
    end
  end

  it "pages with no event lost or repeated while the file grows, and leaves a half-written line for the next read" do
    path = File.join(dir, "events.jsonl")
    line = ->(text) { "#{JSON.generate('type' => 'assistant', 'message' => { 'content' => [ { 'type' => 'text', 'text' => text } ] })}\n" }
    seen = []
    position = 0
    step = lambda do
      read = described_class.read([ path ], from: position, launches: false)
      expect(read["from"]).to eq(position)
      seen.concat(read["events"].map { |e| [ e["seq"], e["text"] ] })
      position = read["next"]
    end

    File.write(path, line.("a") + line.("b"))
    step.call
    File.open(path, "a") { |f| f.write(line.("c")[0, 20]) } # half a line
    step.call
    expect(position).to eq(2)
    File.open(path, "a") { |f| f.write(line.("c")[20..] + line.("d")) }
    step.call
    step.call # nothing new: the same position again
    expect(seen).to eq([ [ 0, "a" ], [ 1, "b" ], [ 2, "c" ], [ 3, "d" ] ])
    expect(described_class.read([ path ], from: -2, launches: false).fetch("events").map { |e| e["seq"] }).to eq([ 2, 3 ])
  end

  it "keeps a position valid when a launch attempt is retired behind it" do
    live = File.join(dir, "events.jsonl")
    File.write(live, %({"type":"paneyard_input","at":"2027-01-01T00:00:00Z","chars":1,"text":"a"}\n{"type":"paneyard_exit","status":1}\n))
    first = described_class.read([ live ], from: 0)
    retired = File.join(dir, "events-20270101T000001.jsonl")
    File.rename(live, retired)
    File.write(live, %({"type":"paneyard_input","at":"2027-01-01T00:00:02Z","chars":1,"text":"b"}\n))

    second = described_class.read([ retired, live ], from: first["next"])

    expect(first["events"].map { |e| e["kind"] }).to eq(%w[status input status])
    expect(second["events"].map { |e| e.values_at("seq", "state", "text") }).to eq([ [ 3, "launch", nil ], [ 4, nil, "b" ] ])
  end

  describe "transcript lines" do
    it "render what the transcript always showed" do
      rendered = ->(name) { described_class.lines(described_class.collect([ fixtures.join("#{name}.jsonl").to_s ], launches: false)) }

      expect(rendered.call("claude")).to eq([
        "> Fix the failing spec.", "Go.", "[claude-haiku-4-5 session sess-1]", "I will look at the spec.",
        '* Read {"file_path":"spec/a_spec.rb"}', "  -> describe A do", "end",
        '* Bash {"command":"bundle exec rspec spec/a_spec.rb"}', "  -> 1 failure", "Fixed.",
        "[turn success, total $0.0123]", "this is not json", "> Again", "[turn error_during_execution, total $0.0200] boom",
        "[session process exited 0]"
      ])
      expect(rendered.call("codex")).to eq([
        "> Add a doc", "[codex thread thr-1]", "Plan the doc", "$ ls docs", "  -> a.md", "b.md", "$ false", "  -> ",
        "* changed docs/c.md, docs/a.md", "* paneyard.report_idle", "* web_search", "Added docs/c.md.",
        "[turn done: 100 in, 30 out]", "[turn process exited 0]", "[turn.failed: rate limited]", "[session process exited 0]"
      ])
      expect(rendered.call("attempt1")).to eq([ "> Resume", "[turn process exited 1]", "[session process exited 1]" ])
    end
  end

  describe "a CLI's own session log" do
    it "reads claude's and codex's log files as the same events" do
      claude = File.join(dir, "claude.jsonl")
      File.write(claude, [
        { "type" => "queue-operation" },
        { "type" => "user", "timestamp" => "2027-01-01T01:00:00.000Z", "message" => { "role" => "user", "content" => "Do the thing" } },
        { "type" => "assistant", "timestamp" => "2027-01-01T01:00:01.000Z", "message" => { "role" => "assistant", "content" => [
          { "type" => "tool_use", "id" => "c1", "name" => "Bash", "input" => { "command" => "ls" } } ] } },
        { "type" => "user", "timestamp" => "2027-01-01T01:00:02.000Z", "message" => { "role" => "user", "content" => [
          { "type" => "tool_result", "tool_use_id" => "c1", "content" => "a" } ] } }
      ].map { |l| "#{JSON.generate(l)}\n" }.join)
      rollout = File.join(dir, "rollout.jsonl")
      File.write(rollout, [
        { "type" => "session_meta", "timestamp" => "2027-01-01T02:00:00Z", "payload" => { "id" => "thr", "cwd" => "/w" } },
        { "type" => "response_item", "timestamp" => "2027-01-01T02:00:01Z", "payload" => { "type" => "message", "role" => "user", "content" => [ { "type" => "input_text", "text" => "<environment_context>x" } ] } },
        { "type" => "response_item", "timestamp" => "2027-01-01T02:00:02Z", "payload" => { "type" => "message", "role" => "user", "content" => [ { "type" => "input_text", "text" => "Do it" } ] } },
        { "type" => "response_item", "timestamp" => "2027-01-01T02:00:03Z", "payload" => { "type" => "function_call", "name" => "exec_command", "arguments" => '{"cmd":"ls"}', "call_id" => "k1" } },
        { "type" => "response_item", "timestamp" => "2027-01-01T02:00:04Z", "payload" => { "type" => "function_call_output", "call_id" => "k1", "output" => '{"output":"a\n","metadata":{"exit_code":0}}' } },
        { "type" => "event_msg", "timestamp" => "2027-01-01T02:00:05Z", "payload" => { "type" => "agent_message", "message" => "dup" } },
        { "type" => "response_item", "timestamp" => "2027-01-01T02:00:05Z", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Done" } ] } },
        { "type" => "event_msg", "timestamp" => "2027-01-01T02:00:06Z", "payload" => { "type" => "task_complete" } }
      ].map { |l| "#{JSON.generate(l)}\n" }.join)

      claude_events = described_class.read([ claude ], from: 0, launches: false)["events"]
      codex_events = described_class.read([ rollout ], from: 0, launches: false)["events"]

      expect(claude_events.map { |e| e.values_at("kind", "at") }).to eq([ [ "input", "2027-01-01T01:00:00.000Z" ], [ "tool_call", "2027-01-01T01:00:01.000Z" ], [ "tool_result", "2027-01-01T01:00:02.000Z" ] ])
      expect(codex_events.map { |e| e["kind"] }).to eq(%w[status input tool_call tool_result message status])
      expect(codex_events[2]).to include("id" => "k1", "name" => "exec_command", "input" => { "cmd" => "ls" })
      expect(codex_events[3]).to include("id" => "k1", "ok" => true, "text" => "a\n")
    end
  end
end
