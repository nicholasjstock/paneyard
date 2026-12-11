require "tmpdir"

# Runs a FakeHerdr::Server on a throwaway socket for the duration of an
# example and points Orchestrator::Runner::Herdr at it -- the real client, the real
# wire protocol, and real agent processes, but never the operator's herdr.
#
#   it "...", :fake_herdr do
#     fake_herdr.requests_for("workspace.create")
#   end
#
# FAKE_AGENT_MODE for the agents it launches defaults to "manual" (the spec
# reports on the session's behalf, over /mcp/run, when it wants to); set
# `fake_agent_mode:` to change it, or `fake_agent_command:` to launch
# something else entirely (e.g. a CLI that dies on startup).
module FakeHerdrHelper
  def fake_herdr
    @fake_herdr
  end
end

RSpec.configure do |config|
  config.include FakeHerdrHelper

  config.around(:each, :fake_herdr) do |example|
    dir = Dir.mktmpdir("fh")
    mode = example.metadata[:fake_agent_mode] || "manual"
    @fake_herdr = FakeHerdr::Server.new(
      socket_path: File.join(dir, "herdr.sock"), agent_env: { "FAKE_AGENT_MODE" => mode, "FAKE_AGENT_WORK_SECONDS" => "0.6" },
      agent_command: example.metadata[:fake_agent_command]
    ).start
    original = ENV["HERDR_SOCKET_PATH"]
    ENV["HERDR_SOCKET_PATH"] = @fake_herdr.socket_path
    example.run
  ensure
    ENV["HERDR_SOCKET_PATH"] = original
    @fake_herdr&.stop
    FileUtils.rm_rf(dir) if dir
  end
end

# Named herdr sessions (a headless run's, Orchestrator::Runner::HerdrSessions)
# under :fake_herdr: one in-process FakeHerdr::Server per session name, on a
# socket beside the default fake's, started and stopped as the runner asks.
#
#   fake_herdr_sessions.server("pyd-...").requests_for("agent.start")
class FakeHerdrSessions
  def initialize(dir, agent_env:)
    @dir = dir
    @agent_env = agent_env
    @servers = {}
    @started = []
  end

  attr_reader :started

  def socket_path(name)
    File.join(@dir, "#{name}.sock")
  end

  def start(name, socket_path, log: nil)
    @started << name
    @servers[name] = FakeHerdr::Server.new(socket_path:, agent_env: @agent_env).start
  end

  def stop(name, _socket_path)
    @servers.delete(name)&.stop
  end

  def server(name)
    @servers.fetch(name)
  end

  def names
    @servers.keys
  end

  def stop_all
    @servers.each_value(&:stop)
    @servers.clear
  end
end

module FakeHerdrSessionsHelper
  def fake_herdr_sessions
    @fake_herdr_sessions
  end
end

RSpec.configure do |config|
  config.include FakeHerdrSessionsHelper

  config.around(:each, :fake_herdr) do |example|
    dir = Dir.mktmpdir("hs")
    mode = example.metadata[:fake_agent_mode] || "manual"
    @fake_herdr_sessions = FakeHerdrSessions.new(dir, agent_env: { "FAKE_AGENT_MODE" => mode, "FAKE_AGENT_WORK_SECONDS" => "0.6" })
    Orchestrator::Runner::HerdrSessions.fake = @fake_herdr_sessions
    example.run
  ensure
    Orchestrator::Runner::HerdrSessions.fake = nil
    Orchestrator::Runner::HerdrSessions.sockets.clear
    @fake_herdr_sessions&.stop_all
    FileUtils.rm_rf(dir) if dir
  end
end
