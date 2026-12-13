require "rails_helper"

RSpec.describe Orchestrator::Runner::SubscriptionUsage do
  include ActiveSupport::Testing::TimeHelpers

  let(:claude) { Orchestrator::Runner::ClaudeSubscriptionUsage }
  let(:codex) { Orchestrator::Runner::CodexSubscriptionUsage }

  let(:shell_env) { { "PATH" => "/test/bin" } }

  before { allow(Orchestrator::Runner::ShellEnvironment).to receive(:for).and_return(shell_env) }

  around { |example| travel_to(Time.utc(2026, 12, 13, 12)) { example.run } }

  it "reports only Claude's account windows and keeps the original observation time in the cache" do
    allow(claude).to receive(:access_token).and_return("private")
    expect(claude).to receive(:account_usage).with("private").once.and_return(
      "five_hour" => { "utilization" => 28, "utilization_precise" => 28.5, "resets_at" => 3.hours.from_now.iso8601 },
      "seven_day" => { "utilization" => 49, "resets_at" => 4.days.from_now.iso8601 },
      "extra_usage" => { "used_credits" => 14 }
    )

    observed = described_class.read("claude")
    expect(observed).to eq(
      "observedAt" => Time.current.iso8601,
      "windows" => [
        { "id" => "five-hour", "usedFraction" => 0.285, "resetAt" => 3.hours.from_now.iso8601, "durationSeconds" => 18_000 },
        { "id" => "weekly", "usedFraction" => 0.49, "resetAt" => 4.days.from_now.iso8601, "durationSeconds" => 604_800 }
      ]
    )
    travel 30.seconds
    expect(described_class.read("claude")).to eq(observed)
  end

  it "reads Codex limits through its account RPC without opening a thread" do
    stdin = StringIO.new
    stdout = StringIO.new([
      { id: 1, result: {} },
      { method: "account/rateLimits/updated", params: {} },
      { id: 2, result: { rateLimitsByLimitId: { codex: {
        primary: { usedPercent: 33, windowDurationMins: 300, resetsAt: 4.hours.from_now.to_i },
        secondary: { usedPercent: 75, windowDurationMins: 10_080, resetsAt: 6.days.from_now.to_i },
        planType: "private"
      } } } }
    ].map { |message| JSON.generate(message) }.join("\n"))
    child = double("child", join: true)
    expect(Open3).to receive(:popen2).with(shell_env, "codex", "app-server", "--listen", "stdio://",
      err: File::NULL, pgroup: true, unsetenv_others: true)
      .and_yield(stdin, stdout, child)

    observation = described_class.read("codex")
    expect(observation.fetch("windows").pluck("usedFraction")).to eq([ 0.33, 0.75 ])
    expect(observation.to_json).not_to include("private")
    expect(stdin.string.lines.map { |line| JSON.parse(line).fetch("method") })
      .to eq(%w[initialize initialized account/rateLimits/read])
  end

  it "keeps a zero-usage window without inventing its reset time" do
    allow(claude).to receive(:access_token).and_return("private")
    allow(claude).to receive(:account_usage).and_return(
      "five_hour" => { "utilization" => 0, "resets_at" => nil }
    )

    expect(described_class.read("claude").fetch("windows")).to eq([
      { "id" => "five-hour", "usedFraction" => 0.0, "durationSeconds" => 18_000, "resetAt" => nil }
    ])
  end

  it "returns no reading when current counters are unavailable" do
    allow(codex).to receive(:account_limits).and_return(
      "rateLimits" => { "primary" => { "usedPercent" => 100, "windowDurationMins" => 300, "resetsAt" => 1.minute.ago.to_i } }
    )

    expect(described_class.read("codex")).to be_nil
  end
end
