require "rails_helper"

# The sound a job's idle and end notifications ask herdr for, through the two
# places that send them.
RSpec.describe Orchestrator::RunNotification, :fake_herdr do
  around do |example|
    before = ENV.delete("PANEYARD_UNATTENDED_NOTIFY")
    example.run
  ensure
    ENV["PANEYARD_UNATTENDED_NOTIFY"] = before
  end

  def session_for(job_config: {}, execution_mode: "interactive", **session_attributes)
    run = create_run(job_config:, execution_mode:)
    create_run_and_session(run:, **session_attributes).last
  end

  def process_session(**) = session_for(job_config: { "backend" => "process" }, **)

  # The sounds of the idle report's and the session end's notifications.
  def sounds(session, outcome)
    shown = fake_herdr.requests_for("notification.show").size
    Orchestrator::RunIdleReport.call(run: session.run, session:, outcome:, summary: "Report")
    Orchestrator::RunSessionRunner.send(:notify, session, outcome:)
    fake_herdr.requests_for("notification.show").drop(shown).map { it["sound"] }
  end

  it "is silent for a process-backend job by default, whatever the outcome, and still shows it" do
    session = process_session
    %w[done failed blocked].each { |outcome| expect(sounds(session, outcome)).to eq(%w[none none]) }
  end

  it "keeps the sounds of herdr jobs, interactive or headless, under every setting" do
    sessions = [ session_for, session_for(execution_mode: "headless", herdr_session: "lab") ]
    [ nil, "quiet", "sound", "off" ].each do |value|
      ENV["PANEYARD_UNATTENDED_NOTIFY"] = value
      sessions.each do |session|
        expect(sounds(session, "done")).to eq(%w[done done])
        expect(sounds(session, "failed")).to eq(%w[request request])
      end
    end
  end

  it "follows PANEYARD_UNATTENDED_NOTIFY for a process-backend job" do
    session = process_session
    { "quiet" => %w[none none], "sound" => %w[done done], "off" => [], "loud" => %w[none none] }.each do |value, expected|
      ENV["PANEYARD_UNATTENDED_NOTIFY"] = value
      expect(sounds(session, "done")).to eq(expected), value
    end
    ENV["PANEYARD_UNATTENDED_NOTIFY"] = "sound"
    expect(sounds(session, "blocked")).to eq(%w[request request])
  end

  it "keeps the sound of a process-backend session the operator took over" do
    ENV["PANEYARD_UNATTENDED_NOTIFY"] = "off"
    expect(sounds(process_session(taken_over_at: Time.current), "done")).to eq(%w[done done])
  end
end
