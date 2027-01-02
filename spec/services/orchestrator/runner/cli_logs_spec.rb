require "rails_helper"

# A herdr session's structured events come from the CLI's own session log,
# live or as the saved copy, else no events and a reason.
RSpec.describe Orchestrator::Runner::CliLogs, :transcripts do
  let(:root) { Dir.mktmpdir("cli-logs-spec") }
  let(:runtime_root) { File.join(root, "run_sessions") }
  let(:claude_dir) { File.join(root, "claude") }
  let(:codex_home) { File.join(root, "codex") }
  let(:worktree) { File.join(root, "worktrees", "fix-a1b2").tap { |path| FileUtils.mkdir_p(path) } }
  let(:project) { File.join(claude_dir, "projects", File.realpath(worktree).gsub(/[^A-Za-z0-9]/, "-")) }

  before do
    allow(Orchestrator::Runner::Transcripts).to receive_messages(claude_config_dir: claude_dir, usual_claude_config_dirs: [], codex_home: codex_home)
  end

  after { FileUtils.rm_rf(root) }

  def write(path, *lines)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, lines.map { |line| "#{JSON.generate(line)}\n" }.join)
  end

  def user(text) = { "type" => "user", "message" => { "role" => "user", "content" => text } }

  def events(live:, driver: "claude", cli_session_id: nil)
    described_class.events(runtime_root:, run_id: "run-1", driver:, cwd: worktree, cli_session_id:, since: Time.now.utc.iso8601, live:, from: 0)
  end

  it "reads the CLI's log in place while the session runs, the one named by its session id" do
    write(File.join(project, "old.jsonl"), user("old"))
    write(File.join(project, "abc-123.jsonl"), user("mine"))
    File.utime(Time.now + 60, Time.now + 60, File.join(project, "old.jsonl"))

    answer = events(live: true, cli_session_id: "abc-123")

    expect(answer).to include("schema" => 1, "source" => "cli_log", "agent_status" => nil, "exited" => nil, "from" => 0, "next" => 1)
    expect(answer["events"].first).to include("seq" => 0, "kind" => "input", "text" => "mine")
    expect(events(live: true)["events"].first["text"]).to eq("old") # no id: the newest
  end

  it "reads the saved copy once the session is over, in preference to the CLI's own directory" do
    write(File.join(project, "abc.jsonl"), user("live"))
    write(File.join(runtime_root, "run-1", "transcripts", "claude", "abc.jsonl"), user("saved"))

    expect(events(live: false)).to include("source" => "saved_transcript", "events" => [ include("text" => "saved") ])
  end

  it "reads a codex rollout whose first line names the worktree" do
    write(File.join(codex_home, "sessions", Time.now.utc.strftime("%Y/%m/%d"), "rollout-x.jsonl"),
      { "type" => "session_meta", "payload" => { "id" => "thr", "cwd" => File.realpath(worktree) } },
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "hi" } ] } })

    expect(events(live: true, driver: "codex")).to include("source" => "cli_log", "events" => [ include("state" => "session"), include("kind" => "message", "text" => "hi") ])
  end

  it "answers no events, source nil and the reason, never a guess, when there is no log" do
    expect(events(live: true)).to include("source" => nil, "events" => [], "next" => 0, "reason" => /no session log for this worktree yet/)
    expect(events(live: false)).to include("source" => nil, "reason" => /no claude session log was kept/)
    expect(events(live: true, driver: "opencode")).to include("source" => nil, "reason" => /no session log file/)
  end

  it "refuses a worktree outside a sandbox's root" do
    ENV["PANEYARD_SANDBOX"] = "1"
    ENV["PANEYARD_SANDBOX_ROOT"] = Dir.mktmpdir("sandbox-root")
    write(File.join(project, "abc.jsonl"), user("outside"))

    expect(events(live: true)).to include("source" => nil, "events" => [], "reason" => /sandbox refuses to read the CLI session log of .* outside/)
  ensure
    ENV.delete("PANEYARD_SANDBOX")
    ENV.delete("PANEYARD_SANDBOX_ROOT")
  end
end
