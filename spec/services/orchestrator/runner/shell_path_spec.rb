require "rails_helper"

RSpec.describe Orchestrator::Runner::ShellPath do
  around do |example|
    Dir.mktmpdir("shell-path") do |dir|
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

  it "puts what the operator's interactive login shell has on PATH before the daemon's own, once" do
    asked = File.join(@dir, "asked")
    fake = shell(%(echo "$1" >> #{asked}; echo "a greeting the shell prints"; PATH="/home/me/.local/bin:/usr/bin"; eval "$2"))
    env = { "SHELL" => fake, "PATH" => "/usr/bin:/bin" }

    expect(described_class.for(env)).to eq("/home/me/.local/bin:/usr/bin:/bin")
    expect(described_class.for(env)).to eq("/home/me/.local/bin:/usr/bin:/bin")
    expect(File.readlines(asked).size).to eq(1)
    expect(File.read(asked)).to eq("-lic\n")
  end

  it "leaves PATH as it is when there is no shell to ask, or the shell says nothing or never answers" do
    expect(described_class.for({ "PATH" => "/usr/bin" })).to eq("/usr/bin")
    expect(described_class.for({ "SHELL" => "/no/such/shell", "PATH" => "/usr/bin" })).to eq("/usr/bin")
    expect(described_class.for({ "SHELL" => shell("exit 3"), "PATH" => "/usr/bin" })).to eq("/usr/bin")
    expect(described_class.ask({ "SHELL" => shell("sleep 30"), "PATH" => "/usr/bin" }, wait: 0.3)).to eq("")
  end
end
