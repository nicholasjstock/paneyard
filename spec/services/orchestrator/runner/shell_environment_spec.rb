require "rails_helper"

RSpec.describe Orchestrator::Runner::ShellEnvironment do
  around do |example|
    Dir.mktmpdir("shell-environment") do |dir|
      @dir = dir
      described_class.forget!
      example.run
      described_class.forget!
    end
  end

  def shell(body)
    path = File.join(@dir, "shell-#{SecureRandom.hex(3)}")
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
    path
  end

  it "adds what the operator's interactive login shell sets, its PATH first, replacing nothing; asked once" do
    asked = File.join(@dir, "asked")
    fake = shell(%(echo "$1" >> #{asked}; echo "a greeting the shell prints"; export PATH="/home/me/.local/bin:/usr/bin" ) +
      %(CLAUDE_CONFIG_DIR=/home/me/.config/claude EDITOR=vi; eval "$2"))
    env = { "SHELL" => fake, "PATH" => "/usr/bin:/bin", "EDITOR" => "nano", "HOME" => "/home/me" }

    2.times do
      expect(described_class.for(env)).to include(
        "PATH" => "/home/me/.local/bin:/usr/bin:/bin", "CLAUDE_CONFIG_DIR" => "/home/me/.config/claude",
        "EDITOR" => "nano", "HOME" => "/home/me", "SHELL" => fake
      )
    end
    expect(described_class.for(env).keys).not_to include("PWD", "SHLVL", "_", "TERM")
    expect(File.read(asked)).to eq("-lic\n")
  end

  it "leaves the environment as it is when there is no shell to ask, or the shell says nothing or never answers" do
    expect(described_class.for({ "PATH" => "/usr/bin" })).to eq("PATH" => "/usr/bin")
    expect(described_class.for({ "SHELL" => "/no/such/shell", "PATH" => "/usr/bin" })).to eq("SHELL" => "/no/such/shell", "PATH" => "/usr/bin")
    quiet = shell("exit 3")
    expect(described_class.for({ "SHELL" => quiet, "PATH" => "/usr/bin" })).to eq("SHELL" => quiet, "PATH" => "/usr/bin")
    expect(described_class.ask({ "SHELL" => shell("sleep 30"), "PATH" => "/usr/bin" }, wait: 0.3)).to eq({})
  end
end
