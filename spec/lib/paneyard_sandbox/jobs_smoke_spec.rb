require "spec_helper"
require "open3"
require "tmpdir"
require_relative "../../../lib/paneyard_sandbox/jobs_smoke"
require_relative "../../../lib/paneyard_plugin"

# script/smoke_jobs's cost gate and the pieces of JobsSmoke that need no
# instance. The smoke test itself runs from the script (docs/operating.md).
RSpec.describe PaneyardSandbox::JobsSmoke do
  let(:app_root) { File.expand_path("../../..", __dir__) }
  let(:script) { File.join(app_root, "script", "smoke_jobs") }

  def smoke_jobs(*args)
    Open3.capture2e({ "PANEYARD_SMOKE_PAID" => nil }, RbConfig.ruby, script, *args)
  end

  it "estimates a paid run by the sessions each group starts" do
    expect(described_class.estimate([ 1 ])).to eq(sessions: { "claude" => 3 }, usd: 0.9)
    all = described_class.estimate(described_class::GROUPS.keys)
    expect(all[:sessions]).to eq("claude" => 15, "codex" => 1)
    expect(all[:usd]).to be_between(3, 10)
  end

  it "prints the estimate and starts nothing with --estimate" do
    output, status = smoke_jobs("--estimate", "--groups", "4")

    expect(status).to be_success
    expect(output).to include("starts 1 claude and 1 codex sessions: about $0.55 at most")
    expect(output).not_to include("smoke jobs:")
  end

  it "refuses a paid run whose estimate is above --max-usd, before starting anything" do
    output, status = smoke_jobs("--paid", "--max-usd", "1")

    expect(status).not_to be_success
    expect(output).to include("refusing: the estimate $4.75 is above --max-usd 1.0")
    expect(output).not_to include("PAID run")
  end

  it "prints its usage for --help and refuses an unknown option, rather than taking either as the output directory" do
    output, status = smoke_jobs("--help")
    expect(status).to be_success
    expect(output).to include("Usage: script/smoke_jobs")
    expect(output).not_to include("dry run")

    output, status = smoke_jobs("--bogus")
    expect(status).not_to be_success
    expect(output).to include("unknown option --bogus")
  end

  it "refuses --careless and --calibrate with --paid" do
    output, status = smoke_jobs("--paid", "--careless", "--estimate")

    expect(status).not_to be_success
    expect(output).to include("dry-run only")
  end

  it "reads the ExecStart, ExecStop and environment of the unit `paneyard service install` writes" do
    Dir.mktmpdir("smoke-unit") do |dir|
      env = { "HOME" => dir, "PATH" => "/opt/a b:/usr/bin", "XDG_STATE_HOME" => "#{dir}/state", "XDG_CONFIG_HOME" => "#{dir}/config" }
      unit = PaneyardPlugin::ServiceUnit.new(paths: PaneyardPlugin::Paths.new(env:, app_root:), env:, platform: "x86_64-linux")
      File.write(File.join(dir, "paneyard.service"), unit.content)

      parsed = described_class.new(app_root:).send(:parse_unit, File.join(dir, "paneyard.service"))

      expect(parsed[:start]).to eq([ unit.paneyard, "start" ])
      expect(parsed[:stop]).to eq([ unit.paneyard, "stop" ])
      expect(parsed[:env]).to eq("PATH" => "/opt/a b:/usr/bin", "XDG_STATE_HOME" => "#{dir}/state", "XDG_CONFIG_HOME" => "#{dir}/config")
    end
  end

  it "scores the share of behaviour checks passed, leaving out cleanup and skipped groups" do
    smoke = described_class.new(app_root:)
    smoke.checks.push({ name: "a", ok: true }, { name: "b", ok: false }, { name: "group 2 skipped", ok: false, skipped: true },
      { name: "cleanup: no process or file left behind", ok: true })

    expect(smoke.score).to eq(0.5)
    expect(smoke).not_to be_passed
  end

  it "keeps a paid session's claude from updating itself, and puts back an operator's link that moved" do
    Dir.mktmpdir do |dir|
      bin = File.join(dir, "bin")
      FileUtils.mkdir_p([ bin, File.join(dir, "versions") ])
      real = File.join(dir, "versions", "2.1.341")
      File.write(real, "#!/bin/sh\n")
      File.chmod(0o755, real)
      File.symlink(real, File.join(bin, "claude"))
      smoke = described_class.new(app_root:, paid: true, env: { "HOME" => dir, "PATH" => bin }, out: StringIO.new)
      expect(smoke.send(:agent_home)).to include("DISABLE_AUTOUPDATER" => "1")

      smoke.instance_variable_set(:@operator_clis, smoke.send(:operator_clis))
      # What claude's updater did with scratch XDG directories: the link moved into scratch.
      File.unlink(File.join(bin, "claude"))
      File.symlink(File.join(dir, "scratch", "data", "claude", "versions", "2.1.341"), File.join(bin, "claude"))
      smoke.send(:check_operator_clis!)

      expect(File.readlink(File.join(bin, "claude"))).to eq(real)
      check = smoke.checks.last
      expect(check).to include(name: "cleanup: the operator's claude and codex are as they were", ok: false)

      smoke.send(:check_operator_clis!)
      expect(smoke.checks.last[:ok]).to be(true)
    end
  end
end
