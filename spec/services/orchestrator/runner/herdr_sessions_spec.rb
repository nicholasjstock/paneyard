require "rails_helper"

RSpec.describe Orchestrator::Runner::HerdrSessions do
  it "qualifies a named session's herdr ids and splits them back" do
    expect(described_class.qualify("pyd-1", "w1:p1")).to eq("pyd-1//w1:p1")
    expect(described_class.split("pyd-1//w1:p1")).to eq([ "pyd-1", "w1:p1" ])
    expect(described_class.split("w1:p1")).to eq([ nil, "w1:p1" ])
    expect(described_class.qualify(nil, "w1")).to eq("w1")
  end

  it "points Runner::Herdr at the session's socket only inside #within" do
    described_class.fake = Struct.new(:dir) { def socket_path(name) = File.join(dir, "#{name}.sock") }.new("/tmp/hs")
    expect(described_class.within("pyd-1") { Orchestrator::Runner::Herdr.socket_path }).to eq("/tmp/hs/pyd-1.sock")
    expect(Orchestrator::Runner::Herdr.socket_path).to eq(ENV["HERDR_SOCKET_PATH"])
  ensure
    described_class.fake = nil
  end

  it "refuses names herdr's sockets could not take" do
    expect(described_class.valid_name?("pyd-20261207-204203-1e44")).to be(true)
    expect(described_class.valid_name?("Bad Name")).to be(false)
    expect(described_class.valid_name?("p#{'x' * 40}")).to be(false)
  end

  it "names a run's session short enough for a Unix socket path" do
    run = Run.new(run_id: "run-20261207-204203-1e44")
    expect(Orchestrator::RunSessionRunner.herdr_session_name(run)).to eq("pyd-20261207-204203-1e44")
  end

  it "tells a run's own session from a shared one" do
    expect(described_class.shared_name?("lab")).to be(true)
    expect(described_class.shared_name?("pyd-20261207-204203-1e44")).to be(false)
    expect(described_class.shared_name?("default")).to be(false)
    expect(described_class.shared_name?(nil)).to be(false)
  end

  it "starts one server when two runs ensure the same session at once" do
    started = Queue.new
    fake = Class.new do
      define_method(:socket_path) { |name| "/tmp/hs-lock/#{name}.sock" }
      define_method(:start) { |name, _path, log:| started << name; sleep 0.3 }
      define_method(:stop) { |*| nil }
    end.new
    described_class.fake = fake
    up = false
    allow(described_class).to receive(:running?) { up }
    allow(fake).to receive(:start).and_wrap_original { |original, *args, **kwargs| original.call(*args, **kwargs); up = true }

    Dir.mktmpdir("hs-lock") do |dir|
      threads = 2.times.map { Thread.new { described_class.ensure!("lab", log_dir: dir) } }
      threads.each(&:join)
    end
    expect(started.size).to eq(1)
  ensure
    described_class.fake = nil
  end

  it "never starts a real herdr session from a fake-herdr sandbox" do
    allow(Orchestrator::Sandbox).to receive_messages(enabled?: true, real_herdr?: false)
    expect { Orchestrator::Sandbox.guard_real_herdr_session! }.to raise_error(Orchestrator::Sandbox::Violation)
  end
  describe "which herdr binary it runs" do
    around do |example|
      saved = ENV.to_h.slice("PANEYARD_HERDR_BIN", "HERDR_BIN_PATH", "PATH")
      # No real herdr on PATH: plain "herdr" must fail, never reach the operator's.
      ENV["PATH"] = "/usr/bin:/bin"
      Dir.mktmpdir("herdr-bin") do |dir|
        @dir = dir
        example.run
      end
    ensure
      %w[PANEYARD_HERDR_BIN HERDR_BIN_PATH PATH].each { |key| ENV[key] = saved[key] }
    end

    # A stand-in herdr that only says who it is.
    def fake_herdr(name)
      path = File.join(@dir, name)
      File.write(path, "#!/bin/sh\necho #{name}\n")
      File.chmod(0o755, path)
      path
    end

    it "uses herdr's own HERDR_BIN_PATH when PANEYARD_HERDR_BIN is unset" do
      ENV.delete("PANEYARD_HERDR_BIN")
      ENV["HERDR_BIN_PATH"] = fake_herdr("from-herdr-bin-path")
      expect(described_class.herdr_cli("session", "list", "--json")).to eq("from-herdr-bin-path\n")
    end

    it "prefers PANEYARD_HERDR_BIN to HERDR_BIN_PATH" do
      ENV["PANEYARD_HERDR_BIN"] = fake_herdr("from-paneyard-herdr-bin")
      ENV["HERDR_BIN_PATH"] = fake_herdr("from-herdr-bin-path")
      expect(described_class.herdr_cli("session", "list", "--json")).to eq("from-paneyard-herdr-bin\n")
    end
  end

  # A headless run's panes inherit the named session server's environment.
  # A real Paneyard process (bin/rails, so config/boot.rb and Bundler set up
  # as in production) starts it through a stand-in herdr that only records
  # the environment it got: Paneyard's own Ruby must not be in it, the
  # environment Paneyard itself was started with must be.
  describe "the environment a named session's server starts with" do
    def spawn_env_of_session_server(operator_env, paneyard_env)
      Dir.mktmpdir("herdr-env") do |dir|
        herdr = File.join(dir, "herdr")
        File.write(herdr, "#!/bin/sh\nenv\n")
        File.chmod(0o755, herdr)
        log = File.join(dir, "server.log")
        script = <<~RUBY
          puts JSON.generate(ENV.to_h)
          Orchestrator::Runner::HerdrSessions.start_real("pyd-env", #{log.inspect})
          50.times { break if File.size?(#{log.inspect}); sleep 0.1 }
        RUBY
        env = ENV.to_h.reject { |key, _| key.start_with?("BUNDLE_", "BUNDLER_", "PANEYARD_", "HERDR_") || %w[RUBYOPT RUBYLIB GEM_HOME GEM_PATH RAILS_ENV RACK_ENV].include?(key) }
          .merge(operator_env, paneyard_env, "PANEYARD_HERDR_BIN" => herdr)
        output, error, status = Open3.capture3(env, RbConfig.ruby, "bin/rails", "runner", "-e", "test", script,
          chdir: Rails.root.to_s, unsetenv_others: true)
        raise "bin/rails runner failed: #{error}" unless status.success?

        [ JSON.parse(output.lines.last), File.read(log).lines.to_h { |line| line.chomp.split("=", 2) } ]
      end
    end

    it "leaves out Paneyard's Bundler activation, Rails environment and Ruby on PATH, and keeps the operator's own" do
      operator = { "BUNDLE_JOBS" => "3", "RUBYLIB" => "/operator/rubylib", "OPERATOR_SPEC_SETTING" => "kept" }
      # The operator's own PATH: everything outside Paneyard's folder. Where
      # this checkout's bundle lives must not matter (CI installs it in
      # vendor/bundle, with its bin directory on PATH).
      app_roots = [ Rails.root.to_s, File.realpath(Rails.root) ].uniq.map { |root| File.join(root, "") }
      operator_path = ENV["PATH"].split(File::PATH_SEPARATOR)
        .reject { |entry| app_roots.any? { |root| File.join(File.expand_path(entry), "").start_with?(root) } }
        .push("/operator/bin")
      # As the plugin daemon starts it: its bundled Ruby first on PATH, a
      # bundle inside the app on it as well, and a RAILS_ENV of its own
      # (production there; test here, to boot safely).
      runtime_bin = Rails.root.join(".paneyard/runtime/bin").to_s
      vendor_bin = Rails.root.join("vendor/bundle/ruby/#{RbConfig::CONFIG['ruby_version']}/bin").to_s
      paneyard, server = spawn_env_of_session_server(operator,
        "PATH" => [ runtime_bin, *operator_path, vendor_bin ].join(File::PATH_SEPARATOR))

      # Paneyard's own process really runs under Bundler (else this proves nothing).
      expect(paneyard["RUBYOPT"]).to include("bundler/setup")
      expect(paneyard["BUNDLE_GEMFILE"]).to eq(Rails.root.join("Gemfile").to_s)
      expect(paneyard["RAILS_ENV"]).to eq("test")
      expect(paneyard["PATH"].split(File::PATH_SEPARATOR)).to include(runtime_bin)

      expect(server.keys.grep(/\ABUNDLER_/)).to be_empty
      expect(server).not_to include("RUBYOPT", "BUNDLE_GEMFILE", "BUNDLE_BIN_PATH", "GEM_HOME", "RAILS_ENV")
      # The control: what the operator set themselves gets through.
      expect(server).to include(operator)
      expect(server["PATH"]).to eq(operator_path.join(File::PATH_SEPARATOR))
    end

    # As seen in real jobs: the plugin daemon's own settings and secret, and
    # the herdr plugin-command variables of the `restart` action that
    # started it, whose context names the operator's own pane.
    it "leaves out the daemon's own settings, secrets and herdr plugin-action variables" do
      daemon = {
        "HERDR_PLUGIN_ACTION_ID" => "restart",
        "HERDR_PLUGIN_CONTEXT_JSON" => '{"pane_id":"w1:p1"}',
        "HERDR_PLUGIN_STATE_DIR" => "/operator/state/paneyard",
        "HERDR_SOCKET_PATH" => "/operator/herdr.sock",
        "HERDR_SESSION" => "operator",
        "SECRET_KEY_BASE" => "spec-not-a-secret",
        "PORT" => "7263", "BINDING" => "127.0.0.1", "PIDFILE" => "/operator/state/puma.pid",
        "PANEYARD_RUNTIME_DIR" => "/operator/state/runtime",
        "PANEYARD_RAILS_URL" => "http://127.0.0.1:7263",
        "BUNDLER_VERSION" => "2.6.9",
        "PUMA_INHERIT_0" => "9:tcp://100.64.0.1:3100"
      }
      operator = { "OPERATOR_SPEC_SETTING" => "kept", "HERDR_SPEC_OPERATOR" => "kept" }
      paneyard, server = spawn_env_of_session_server(operator, daemon)

      # Paneyard's own process really has them (else this proves nothing).
      expect(paneyard).to include(daemon.except("BUNDLER_VERSION"))

      expect(server.keys & daemon.keys).to be_empty
      expect(server.keys.grep(/\A(PANEYARD_|HERDR_PLUGIN_|PUMA_)/)).to be_empty
      expect(server).to include(operator)
    end
  end
end
