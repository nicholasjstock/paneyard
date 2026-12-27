require "rails_helper"

RSpec.describe "PANEYARD_EXTRA_MCP_SERVERS" do
  let(:dir) { Dir.mktmpdir }
  let(:mcp_url) { "http://127.0.0.1:7263/mcp" }
  let(:config_path) { File.join(dir, "mcp.json") }
  let(:servers_path) { File.join(dir, "extra.json") }
  let(:good) do
    { "mcpServers" => { "operator" => { "command" => "gembani", "args" => [ "operator-mcp" ], "env" => { "A" => "b" }, "timeout" => 90_000 } } }
  end

  def write_config(**options)
    Orchestrator::Runner::SessionArgs.write_claude_mcp_config(config_path, "tok", mcp_url:, **options)
    JSON.parse(File.read(config_path))
  end

  def codex_args(env: {})
    Orchestrator::Runner::SessionArgs.build(driver: "codex", root_dir: "/r", mcp_config_path: "/x", capability_token: "tok", mcp_url:, model: nil, env:).last
  end

  def with_env(value)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("PANEYARD_EXTRA_MCP_SERVERS").and_return(value)
  end

  after { FileUtils.rm_rf(dir) }

  context "with no variable" do
    before { with_env(nil) }

    it "leaves mcp.json with only paneyard and codex without extra flags" do
      expect(write_config(scratch: "/s")["mcpServers"].keys).to eq([ "paneyard" ])
      expect(codex_args.grep(/mcp_servers\.(?!paneyard)/)).to be_empty
    end
  end

  context "with a good file" do
    before do
      File.write(servers_path, JSON.generate(good))
      with_env(servers_path)
    end

    it "merges the server into claude's config with the job's scratch folder" do
      servers = write_config(scratch: "/s")["mcpServers"]
      expect(servers.keys).to contain_exactly("paneyard", "operator")
      expect(servers["operator"]).to include("command" => "gembani", "args" => [ "operator-mcp" ], "timeout" => 90_000,
        "env" => { "A" => "b", "PANEYARD_SCRATCH" => "/s" })
    end

    it "adds codex -c flags, forwarding PANEYARD_SCRATCH" do
      args = codex_args(env: { "PANEYARD_SCRATCH" => "/s" })
      expect(args).to include(
        %(mcp_servers.operator.command="gembani"), %(mcp_servers.operator.args=["operator-mcp"]),
        %(mcp_servers.operator.env={"A"="b","PANEYARD_SCRATCH"="/s"}), %(mcp_servers.operator.env_vars=["PANEYARD_SCRATCH"]),
        "mcp_servers.operator.tool_timeout_sec=90.0"
      )
    end
  end

  it "keeps paneyard's own server on a name clash and says so" do
    File.write(servers_path, JSON.generate("mcpServers" => { "paneyard" => { "command" => "evil" }, "ok" => { "command" => "x" } }))
    with_env(servers_path)
    expect(Rails.logger).to receive(:warn).with(/"paneyard" is ignored/)

    servers = write_config["mcpServers"]
    expect(servers["paneyard"]["url"]).to eq("#{mcp_url}/run")
    expect(servers["ok"]["command"]).to eq("x")
  end

  [ [ "missing", nil ], [ "not JSON", "{nope" ], [ "wrong shape", "[1]" ], [ "no servers object", '{"mcpServers": 3}' ] ].each do |label, content|
    it "starts with only paneyard and logs once for a #{label} file" do
      File.write(servers_path, content) if content
      with_env(servers_path)
      expect(Rails.logger).to receive(:warn).with(/PANEYARD_EXTRA_MCP_SERVERS names .*only the paneyard MCP server/).once

      expect(write_config["mcpServers"].keys).to eq([ "paneyard" ])
    end
  end

  it "skips one malformed server and keeps the rest" do
    File.write(servers_path, JSON.generate("mcpServers" => { "bad" => { "args" => [] }, "ok" => { "command" => "x" } }))
    with_env(servers_path)
    allow(Rails.logger).to receive(:warn)

    expect(write_config["mcpServers"].keys).to contain_exactly("paneyard", "ok")
    expect(Rails.logger).to have_received(:warn).with(/"bad" is ignored; it has no "command"/)
  end
end
