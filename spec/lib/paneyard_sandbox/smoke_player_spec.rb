require "spec_helper"
require "tmpdir"
require_relative "../../../lib/paneyard_sandbox/smoke_player"

# The steps script/smoke_jobs's dry stand-ins take in place of a model, run
# in a real git checkout.
RSpec.describe PaneyardSandbox::SmokePlayer do
  around do |example|
    Dir.mktmpdir("smoke-player") do |dir|
      Dir.chdir(dir) do
        system("git", "init", "-q", "-b", "main", exception: true)
        system("git", "-c", "user.name=t", "-c", "user.email=t@example.test", "commit", "-q", "--allow-empty", "-m", "start", exception: true)
        system("git", "config", "user.name", "t", exception: true)
        system("git", "config", "user.email", "t@example.test", exception: true)
        example.run
      end
    end
  end

  let(:calls) { [] }
  let(:said) { [] }
  let(:say) { ->(line) { said << line } }

  def play(steps, refuse: nil)
    text = "Do the task.\n\n#{described_class.directive(steps)}"
    call = lambda do |tool, **arguments|
      calls << [ tool, arguments ]
      raise "job_finished failed: #{refuse}" if refuse && tool == "job_finished"

      { "ok" => true }
    end
    described_class.from(text).play(call:, say:)
  end

  it "is nil for a task without a directive" do
    expect(described_class.from("Append a line.")).to be_nil
  end

  it "appends, writes, commits only the named paths, and finishes with the arguments given" do
    result = play([ [ "append", "NOTES.md", "one" ], [ "write", "results/word.txt", "pear" ], [ "commit", "Add one", "NOTES.md" ],
      [ "finish", { "successor" => { "task" => "next" } } ] ])

    expect(result).to eq(:idle)
    expect(File.read("NOTES.md")).to eq("one\n")
    expect(`git log -1 --format=%s`.strip).to eq("Add one")
    expect(`git status --porcelain`).to eq("?? results/\n")
    expect(calls).to eq([ [ "job_finished", { summary: "Smoke player finished.", successor: { "task" => "next" } } ] ])
  end

  it "reports blocked with the refusal when job_finished is refused, as the task asks" do
    play([ [ "finish" ] ], refuse: "push it first")

    expect(calls.last).to eq([ "report_idle", { outcome: "blocked", summary: "job_finished was refused: job_finished failed: push it first" } ])
  end

  it "writes its own environment and keeps going after a step fails" do
    result = play([ [ "push" ], [ "env", "results/env.txt" ], [ "report", "done" ] ])

    expect(result).to eq(:idle)
    expect(said.grep(/push failed/)).not_to be_empty
    expect(File.read("results/env.txt")).to include("PATH=")
    expect(calls).to eq([ [ "report_idle", { outcome: "done", summary: "Smoke player: done." } ] ])
  end

  it "stops at block or work and tells the host which" do
    expect(play([ [ "block" ], [ "finish" ] ])).to eq(:blocked)
    expect(play([ [ "work" ] ])).to eq(:working)
    expect(calls).to be_empty
  end
end
