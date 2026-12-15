require "rails_helper"

# 2026-12-15: a Paneyard started with no LANG or LC_* (a supervisor's
# `env -i`) gave script/process_session a US-ASCII default encoding, and a job
# whose brief had one character outside ASCII died before its session
# started. The script runs here with LANG, LC_ALL and LC_CTYPE unset whatever
# this process's own locale is, with the fake agent as claude and codex.
RSpec.describe "A process-backend job's text whatever the locale" do
  let(:root) { Dir.mktmpdir("process-utf8") }
  let(:runtime_root) { File.join(root, "runtime") }
  let(:cwd) { File.join(root, "work").tap { FileUtils.mkdir_p(it) } }
  let(:id) { "process//utf8-1a2b3c" }
  let(:dir) { Orchestrator::Runner::Process.session_dir(runtime_root, id) }
  let(:fake_agent) { [ RbConfig.ruby, Rails.root.join("script", "fake_agent").to_s ] }
  # A multi-byte character, curly quotes, an accented letter, a dash and
  # an emoji; the fake agent echoes the last line it read.
  let(:instructions) { "Do the job \u2192 caf\u00e9 \u2014 na\u00efve\n\u201cquoted\u201d \u{1F642} last line \u{1F389}\n" }
  let(:message) { "And then \u00e9t\u00e9 \u2192 \u{1F680} done" }
  let(:pids) { [] }

  after do
    pids.each { |pid| Orchestrator::Runner::Process.stop!(pid) }
    Orchestrator::Runner::Process.agent_command = nil
    FileUtils.rm_rf(root)
  end

  # Only what the script and the fake agent need: no locale at all.
  def bare_env
    { "PATH" => ENV.fetch("PATH"), "HOME" => root, "FAKE_AGENT_MODE" => "manual",
      "FAKE_AGENT_WORK_SECONDS" => "0", "FAKE_AGENT_CONVERSATIONS_DIR" => File.join(root, "conversations") }
  end

  def start_script(driver, prompt_bytes)
    FileUtils.mkdir_p(File.join(dir, "inbox", "delivered"))
    prompt_path = File.join(root, "prompt.txt")
    File.binwrite(prompt_path, prompt_bytes)
    launch = { "driver" => driver, "cwd" => cwd, "prompt_path" => prompt_path }
    launch.merge!(driver == "claude" ? { "argv" => [ *fake_agent, "-p", "--input-format", "stream-json", "--output-format", "stream-json" ] } : { "exec_argv" => [ *fake_agent, "exec", "--json" ] })
    File.write(File.join(dir, "launch.json"), JSON.generate(launch))
    pid = Process.spawn(bare_env, RbConfig.ruby, Rails.root.join("script", "process_session").to_s, dir,
      unsetenv_others: true, pgroup: true, chdir: cwd, in: File::NULL, out: [ File.join(dir, "supervisor.log"), "a" ], err: [ :child, :out ])
    Process.detach(pid)
    File.write(File.join(dir, "pid"), "#{pid}\n")
    pids << pid
  end

  def events
    File.exist?(File.join(dir, "events.jsonl")) ? File.readlines(File.join(dir, "events.jsonl")).filter_map { JSON.parse(it) rescue nil } : []
  end

  def said
    events.flat_map { |event| Array(event.dig("message", "content")).map { it["text"] } + [ event.dig("item", "text") ] }.compact
  end

  def eventually(seconds = 15)
    deadline = Time.now + seconds
    sleep 0.05 until yield || Time.now > deadline
    expect(yield).to be_truthy, -> { "timed out; events: #{events}\nsupervisor: #{File.read(File.join(dir, 'supervisor.log')) rescue nil}" }
  end

  %w[claude codex].each do |driver|
    it "starts a #{driver} job and hands it the brief and a later message unchanged" do
      start_script(driver, instructions.b)

      eventually { said.include?("fake agent read: \u201cquoted\u201d \u{1F642} last line \u{1F389}") }
      expect(events.find { it["type"] == "paneyard_input" }["text"]).to eq(instructions)
      expect(events.map { it["type"] }).not_to include("paneyard_exit")

      Orchestrator::Runner::Process.send_prompt(runtime_root, id, message)
      eventually { said.include?("fake agent read: #{message}") }
      expect(events.select { it["type"] == "paneyard_input" }.map { it["text"] }).to eq([ instructions, message ])
      expect(File.read(File.join(dir, "supervisor.log"))).to be_empty
    end
  end

  it "replaces bytes that are not UTF-8, says so, and goes on" do
    start_script("claude", "Fix \xFF\xFE this \u2192 ".b + "\u{1F642}\n".b)

    eventually { said.any? { it.start_with?("fake agent read:") } }
    expect(said).to include("fake agent read: Fix \uFFFD\uFFFD this \u2192 \u{1F642}")
    expect(File.read(File.join(dir, "supervisor.log"))).to include("an input was not valid UTF-8; replaced its invalid bytes")
  end

  it "launches through the runner with no locale in Paneyard's environment, and gives the CLI a UTF-8 one" do
    allow(Orchestrator::Runner::HerdrSessions).to receive(:session_env).and_return(bare_env.except("FAKE_AGENT_MODE"))
    Orchestrator::Runner::Process.agent_command = fake_agent
    spec = { run_id: "run-utf8", driver: "claude", cwd:, model: nil, mcp_url: "http://127.0.0.1:9/mcp/run", herdr_pane_id: id,
      capability_token: "token", resume_session_id: nil, prompt: "#{instructions}[fake-agent: manual]\n#{message}" }
    opened = Orchestrator::Runner::Process.open(spec, runtime_root:)

    launched = Orchestrator::Runner::Process.launch(spec, pane_id: id, mcp_config_path: opened.fetch("mcp_config_path"), runtime_root:)
    pids << launched.fetch("pid")

    expect(launched["cli_session_id"]).to start_with("fake-")
    eventually { said.include?("fake agent read: #{message}") }
    environ = "/proc/#{launched.fetch('pid')}/environ"
    expect(File.binread(environ).split("\0")).to include("LANG=#{Orchestrator::Runner::Locale.default}") if File.exist?(environ)
  end

  it "says in the first line of a launch failure that the brief could not be read, and in which encoding" do
    stand_in = File.join(root, "claude")
    File.write(stand_in, <<~RUBY)
      $stderr.puts "/x/json/common.rb:443:in 'String#encode': \\"\\\\xE2\\" on US-ASCII (Encoding::InvalidByteSequenceError)"
      $stderr.puts "\\tfrom /x/json/common.rb:443:in 'JSON.generate'"
      exit 1
    RUBY
    allow(Orchestrator::Runner::HerdrSessions).to receive(:session_env).and_return(bare_env)
    Orchestrator::Runner::Process.agent_command = [ RbConfig.ruby, stand_in ]
    spec = { run_id: "run-utf8", driver: "claude", cwd:, model: nil, mcp_url: "http://127.0.0.1:9/mcp/run", herdr_pane_id: id,
      capability_token: "token", resume_session_id: nil, prompt: instructions }
    opened = Orchestrator::Runner::Process.open(spec, runtime_root:)

    expect { Orchestrator::Runner::Process.launch(spec, pane_id: id, mcp_config_path: opened.fetch("mcp_config_path"), runtime_root:) }
      .to raise_error(Orchestrator::Runner::LaunchError) { |error|
        expect(error.message.lines.first).to start_with("the claude process for run run-utf8 exited before it started a session (status 1): " \
          "its brief could not be read in the encoding in use (US-ASCII), Encoding::InvalidByteSequenceError: \"\\xE2\" on US-ASCII. Its stderr:")
      }
  end

  it "writes a brief file byte for byte" do
    content = "Brief \u2192 caf\u00e9 \u{1F642}\n"
    brief = Orchestrator::Runner::Scratch.write_brief(runtime_root, "run-utf8", "notes/brief.md" => content)

    expect(File.binread(File.join(brief, "notes", "brief.md"))).to eq(content.b)
    sent = Orchestrator::Runner::Wire.decode(JSON.parse(JSON.generate(Orchestrator::Runner::Wire.encode("files" => { "b.md" => content }))))
    expect(sent.dig("files", "b.md").b).to eq(content.b)
  end
end
