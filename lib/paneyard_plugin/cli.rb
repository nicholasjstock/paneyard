require "digest"
require "io/console"
require "json"
require "open3"
require "shellwords"
require "socket"
require "tempfile"
require "yaml"
require_relative "../paneyard_plugin"

module PaneyardPlugin
  # Every command in herdr-plugin.toml, reached through bin/herdr-plugin
  # (which finds the Ruby first). The *-ui commands run inside herdr popups:
  # line-based prompts, since an action's own output only ever reaches
  # `herdr plugin log list`.
  class Cli
    DRIVERS = %w[claude codex].freeze
    # How each driver's command line names its model (codex also takes
    # `-c model=...`): the fallback when its session log can't be read, since
    # it misses a /model switch.
    MODEL_FLAGS = { "claude" => %w[--model], "codex" => %w[-m --model] }.freeze
    MODEL_CHOICES_SHOWN = 15
    # The keys runs_ui lists live lobbies under, beside the jobs' numbers.
    LOBBY_KEYS = ("a".."p").to_a.freeze

    USAGE = <<~TEXT.freeze
      Usage: paneyard <command>   (bin/paneyard, or bin/herdr-plugin inside herdr)

        startup      start Paneyard if it is not running ([[startup]])
        start | restart | stop | status
                     the daemon, detached; no herdr needed (state: `status` says where)
        setup [--yes]
                     register Paneyard's /mcp/admin with Claude Code and Codex at user scope
                     (`claude mcp add`, `codex mcp add`), showing what it will change first
        service install | uninstall
                     start Paneyard at every login: a systemd user unit (Linux) or a
                     launchd agent (macOS) that runs `paneyard start`
        url          print the daemon's base URL
        attach RUN   watch a process-backend job live (transcript, status, reports) without
                     stopping it; a line typed is sent to the job, /takeover takes it over,
                     ctrl+c detaches and leaves it running
        takeover RUN take over a process-backend job: stop its headless agent and resume
                     its conversation interactively in this terminal
        command [--workspace NAME] [--ref REF] [--port] [--long-lived] [--timeout MINUTES]
                [--env NAME=VALUE]... [--runner NAME] [--attach] -- COMMAND...
                     queue a command session: COMMAND (no agent) in a checkout of the workspace
                     at REF (default its base branch), its log and $PANEYARD_OUT in get_run;
                     --attach follows its log (`paneyard attach` it later the same way)
        mcp-url      print /mcp/admin's URL (and show it as a herdr notification)
        menu-ui | queue-ui | runs-ui | lobby-ui | project-ui | report-ui | close-ui | layout-ui | setup-ui | mcp-ui
                     the interactive popups behind the plugin's actions
    TEXT

    def self.start(argv, env: ENV)
      new(env:).call(argv)
    end

    # How often `paneyard attach` reads the job again.
    ATTACH_POLL_SECONDS = 1.0

    def initialize(env: ENV, out: $stdout, input: $stdin, exec: nil, poll_seconds: ATTACH_POLL_SECONDS)
      @env = env
      @out = out
      @in = input
      @paths = Paths.new(env:)
      # How takeover hands this terminal to the resumed CLI (specs replace it).
      @exec = exec || ->(cwd, command, args) { Dir.chdir(cwd) { Kernel.exec(command, *args) } }
      @poll_seconds = poll_seconds
    end

    def call(argv)
      command = argv.first.to_s.tr("_", "-")
      case command
      when "startup", "start" then start
      when "restart" then restart
      when "stop" then stop
      when "status" then status
      when "url" then puts(base_url)
      when "attach" then attach(argv[1])
      when "takeover" then takeover(argv[1])
      when "command" then queue_command(argv.drop(1))
      when "mcp-url" then mcp_url
      when "menu-ui" then interactive { menu_ui }
      when "queue-ui" then interactive { queue_ui }
      when "runs-ui" then interactive { runs_ui }
      when "lobby-ui" then interactive { lobby_ui }
      when "project-ui" then interactive { project_ui }
      when "report-ui" then interactive { this_run_ui(:report) }
      when "close-ui" then interactive { this_run_ui(:close) }
      when "layout-ui" then interactive { layout_ui }
      when "setup-ui", "mcp-ui" then interactive { mcp_ui }
      when "setup" then setup(argv.drop(1))
      when "service" then service(argv[1])
      else
        @out.puts USAGE
        command.empty? || %w[help -h --help].include?(command) ? 0 : 2
      end.then { |status| status.is_a?(Integer) ? status : 0 }
    rescue Error, Client::Error, SystemCallError => error
      warn "paneyard: #{error.message}"
      1
    end

    private

    attr_reader :paths

    # --- lifecycle --------------------------------------------------------

    def start
      return start_remote if remote

      result = daemon.ensure_running
      report(result)
      announce(result)
    end

    # `paneyard attach <run>`: a live view of a process-backend job that
    # leaves it running. Everything comes through get_run (transcriptFrom:
    # the transcript by position, so a job on a remote runner works too):
    # new transcript lines, the agent's status as it changes, and each new
    # report. A line typed is sent with send_session_message, as the job's
    # next input; /takeover is `paneyard takeover`; ctrl+c or ctrl+d
    # detaches. A herdr-backend job is taken over as before (take_over_session
    # says to attach to it with herdr).
    def attach(run_id)
      raise Error, "usage: paneyard attach <run-id>" if run_id.to_s.strip.empty?

      client = connect!
      workspace = live_run_workspace(client, run_id)
      run = client.run(run_id, workspace:)
      return take_over!(client, run_id, workspace) unless run["backend"] == "process"

      AttachView.new(client:, run_id:, workspace:, input: @in, out: @out, poll_seconds: @poll_seconds,
        take_over: -> { take_over!(client, run_id, workspace) }, command: run["kind"] == "command").call
    end

    # `paneyard command [options] -- COMMAND...`: queue_run's kind command,
    # in the workspace this directory is in unless --workspace names one.
    def queue_command(argv)
      options = { env: {} }
      words = argv.dup
      while (word = words.shift)
        case word
        when "--" then break
        when "--workspace" then options[:workspace] = words.shift
        when "--ref" then options[:ref] = words.shift
        when "--runner" then options[:runner] = words.shift
        when "--timeout" then options[:timeout] = Integer(words.shift.to_s, exception: false) || raise(Error, "--timeout takes minutes")
        when "--port" then options[:port] = true
        when "--long-lived" then options[:long_lived] = true
        when "--attach" then options[:attach] = true
        when "--env"
          name, value = words.shift.to_s.split("=", 2)
          raise Error, "--env takes NAME=VALUE" if name.to_s.empty? || value.nil?

          options[:env][name] = value
        else
          words.unshift(word)
          break
        end
      end
      command = words.size == 1 ? words.first : Shellwords.join(words)
      raise Error, "usage: paneyard command [options] -- COMMAND..." if command.to_s.strip.empty?

      client = connect!
      workspace = options[:workspace] || begin
        dir = context_dir || Dir.pwd
        WorkspaceMatch.workspace_for(client.workspaces, dir, repository: WorkspaceMatch.repository_of(dir).first)&.fetch("name")
      end
      raise Error, "#{Dir.pwd} is not in a Paneyard workspace; pass --workspace" unless workspace

      queued = client.queue_command(command:, workspace:, ref: options[:ref], env: (options[:env] unless options[:env].empty?), port: options[:port],
        long_lived: options[:long_lived], timeout_minutes: options[:timeout], runner: options[:runner])
      puts "Queued #{queued.fetch('runId')}: `#{command}` at #{queued['ref']} on #{queued['runner']} " \
        "(#{queued['longLived'] ? 'long-lived, ' : ''}timeout #{queued['timeoutMinutes']} minutes)."
      return 0 unless options[:attach]

      wait_until_started(client, queued.fetch("runId"), workspace)
      AttachView.new(client:, run_id: queued.fetch("runId"), workspace:, input: @in, out: @out, poll_seconds: @poll_seconds,
        take_over: -> { 0 }, command: true).call
    end

    def wait_until_started(client, run_id, workspace)
      loop do
        run = client.run(run_id, workspace:)
        return if run["session"] || !%w[queued launching].include?(run["status"])

        sleep @poll_seconds
      end
    end

    # `paneyard takeover <run>`: take a process-backend job over in this
    # terminal. take_over_session stops its headless process and answers with
    # the interactive command that resumes its conversation (claude --resume,
    # codex resume), run here in the job's worktree. The job's session stays
    # open, marked as taken over, until it is closed as usual.
    def takeover(run_id)
      raise Error, "usage: paneyard takeover <run-id>" if run_id.to_s.strip.empty?

      client = connect!
      take_over!(client, run_id, live_run_workspace(client, run_id))
    end

    def live_run_workspace(client, run_id)
      workspace = client.runs(include_finished: false, limit: 200).find do |_workspace, listed|
        Array(listed["runs"]).any? { |run| run["runId"] == run_id }
      end&.first
      raise Error, "no live job #{run_id}" unless workspace

      workspace.fetch("name")
    end

    def take_over!(client, run_id, workspace)
      taken = client.take_over(run_id, workspace:)
      cwd = taken.fetch("cwd")
      cwd = remote.to_local(cwd) if remote && !File.directory?(cwd)
      command = [ taken.fetch("command"), *taken.fetch("args") ]
      unless File.directory?(cwd)
        raise Error, "#{run_id} runs on #{taken['runner']}, whose worktree #{cwd} is not on this machine; run there: " \
          "cd #{Shellwords.escape(cwd)} && #{Shellwords.join(command)}"
      end

      puts "Took #{run_id} over; resuming conversation #{taken['cliSessionId']} in #{cwd}. " \
        "Close the job (Paneyard: jobs) when you are done."
      @exec.call(cwd, command.first, command.drop(1))
      0
    end

    def start_remote
      return puts("Paneyard runs on #{remote.host} (#{remote.url}); nothing to start here.") unless remote.runner?

      connect_remote!(quiet: false)
      puts "Paneyard runs on #{remote.host} (#{remote.url}); this machine's runner #{remote.runner_name} is up at " \
        "#{remote.runner_url}."
    end

    def restart
      return restart_runner if remote&.runner?
      raise Error, "Paneyard runs on #{remote.host}: restart it there (herdr plugin action invoke restart --plugin paneyard)." if remote

      result = daemon.restart
      report(result)
      announce(result)
      notify("Paneyard restarted", result.url)
    end

    # In remote mode only this machine's runner is here to restart; the
    # orchestrator is restarted on its own machine.
    def restart_runner
      result = runner_daemon.restart
      puts "This machine's runner #{result.outcome} (pid #{result.pid}) on #{result.url}. Paneyard itself runs on " \
        "#{remote.host}: restart that there."
      register_runner!(Client.new(remote.url, paths: remote), force: true) if remote.up?
      notify("Paneyard runner restarted", remote.runner_url)
    end

    def stop
      stopped_runner = runner_daemon.stop
      puts(daemon.stop ? "Paneyard stopped." : "Paneyard was not running.")
      puts "This machine's runner stopped." if stopped_runner
      notify("Paneyard stopped", "Any action starts it again.")
    end

    def status
      return remote_status if remote

      result = daemon.status
      unless result
        puts "Paneyard is not running. State: #{paths.state_dir}"
        return 3
      end

      puts "Paneyard is running (pid #{result.pid}) at #{result.url}"
      puts "  MCP:    #{result.url}/mcp/admin"
      puts "  herdr:  #{result.herdr_socket || 'default socket'}"
      puts "  state:  #{paths.state_dir}"
      puts "  config: #{paths.env_file}"
      puts "  log:    #{paths.log_file}"
      0
    end

    def remote_status
      reachable = remote.up?
      puts "Paneyard runs on #{remote.host}: #{remote.url} (#{reachable ? 'answering' : 'not answering'})"
      puts "  MCP:    #{remote.url}/mcp/admin"
      remote.prefixes.each { |local, there| puts "  paths:  #{local} here is #{there} there" }
      if remote.runner?
        runner = runner_daemon.status
        puts "  runner: #{remote.runner_name} at #{remote.runner_url}, " +
          (runner ? "running (pid #{runner.pid}) on #{runner.url}" : "not running here (any action starts it)")
        puts "  runner log: #{paths.runner.log_file}"
      end
      puts "  config: #{paths.env_file}"
      reachable ? 0 : 3
    end

    # `paneyard service install|uninstall` (ServiceUnit).
    def service(action)
      unit = ServiceUnit.new(paths:, env: @env)
      case action
      when "install"
        FileUtils.mkdir_p([ File.dirname(unit.path), paths.log_dir ])
        File.write(unit.path, unit.content)
        puts "Wrote #{unit.path}"
        run_service_commands(unit.enable_commands)
        puts "Paneyard now starts at login. `paneyard status` shows its URL; `paneyard setup` connects Claude Code and Codex."
        0
      when "uninstall"
        unless File.exist?(unit.path)
          puts "No login service is installed (#{unit.path})."
          return 0
        end

        run_service_commands(unit.disable_commands, check: false)
        File.delete(unit.path)
        daemon.stop # launchd's bootout leaves the detached daemon running
        puts "Removed #{unit.path}. Paneyard is stopped and will not start at login; `paneyard start` runs it by hand."
        0
      else
        raise Error, "usage: paneyard service install|uninstall"
      end
    end

    def run_service_commands(commands, check: true)
      commands.each do |argv|
        result = run_command(*argv)
        next if result.fetch(:success) || !check

        raise Error, "#{argv.join(' ')} failed: #{result.fetch(:error).strip}"
      end
    end

    def mcp_url
      url = "#{base_url}/mcp/admin"
      puts url
      notify("Paneyard MCP", url)
    end

    def layout_ui
      client = connect!
      dir = context_dir
      raise Error, "herdr did not say which directory this pane is in." unless dir

      repository, = WorkspaceMatch.repository_of(dir)
      workspace = WorkspaceMatch.workspace_for(client.workspaces, dir, repository:)
      unless workspace
        say "This pane is not inside a registered Paneyard workspace."
        return pause
      end

      default = workspace.fetch("defaultLayoutYaml")
      data = YAML.safe_load(workspace["layoutYaml"] || default)
      loop do
        render_layout(workspace.fetch("name"), data)
        choice = ask("[a] add pane  [t] add tab  [e] edit  [d] delete pane  [k] delete tab  [r] reset  [y] YAML  [s] save  [q] cancel: ")&.downcase
        case choice
        when "a" then add_layout_pane(data)
        when "t" then add_layout_tab(data)
        when "e" then edit_layout_pane(data)
        when "d" then delete_layout_pane(data)
        when "k" then delete_layout_tab(data)
        when "r" then data = YAML.safe_load(default)
        when "y" then data = edit_layout_yaml(data)
        when "s"
          layout = YAML.dump(data).delete_prefix("---\n")
          layout = "" if data == YAML.safe_load(default)
          saved = client.update_layout(workspace: workspace.fetch("name"), layout:)
          say bold(saved.fetch("usingDefault") ? "Reset to the default layout." : "Saved the layout.")
          return pause
        when nil, "", "q" then return say("Nothing changed.")
        else say "Unknown choice."
        end
      rescue PaneyardSandbox::McpClient::ToolError => error
        say ""
        say "The layout was not saved:"
        Array(error.payload["problems"]).each { |problem| say "- #{problem}" }
        say(error.payload["message"] || error.message) if Array(error.payload["problems"]).empty?
      end
    end

    def render_layout(name, data)
      heading "#{name} layout"
      Array(data["tabs"]).each_with_index do |tab, tab_index|
        say bold("Tab #{tab_index + 1}: #{tab['name'].to_s.empty? ? '(unnamed)' : tab['name']}")
        Array(tab["panes"]).each_with_index do |entry, pane_index|
          pane = layout_pane(entry)
          split = pane["split"]
          branch = pane_index == Array(tab["panes"]).length - 1 ? "└─" : "├─"
          detail = if split
            "#{split.fetch('direction', 'right')} of #{split['of']}#{split['ratio'] ? " @ #{split['ratio']}" : ''}"
          else
            "root"
          end
          command = pane["command"].to_s.empty? ? "" : " · #{pane['command']}"
          say "  #{tab_index + 1}.#{pane_index + 1} #{branch} #{pane['name']} [#{detail}]#{command}"
        end
      end
      say ""
    end

    def add_layout_pane(data)
      tabs = Array(data["tabs"])
      tab = choose_layout_tab(tabs)
      return unless tab

      panes = Array(tab["panes"])
      name = ask("Pane name: ")
      problem = layout_name_problem(data, name)
      return say(problem) if problem

      pane = { "name" => name, "command" => ask("Command (blank for a shell): ").to_s }
      unless panes.empty?
        say "Split from: #{panes.map.with_index(1) { |entry, index| "#{index}=#{layout_pane(entry)['name']}" }.join(', ')}"
        source_number = ask("Pane number: ").to_i
        source = panes[source_number - 1] if source_number.positive?
        return say("No such pane.") unless source

        direction = ask("Direction [right/down] (right): ")
        ratio = ask("Ratio 0.1–0.9 (blank for automatic): ")
        split = { "of" => layout_pane(source)["name"], "direction" => direction.to_s.empty? ? "right" : direction }
        split["ratio"] = ratio.to_f unless ratio.to_s.empty?
        pane["split"] = split
      end
      pane.delete("command") if pane["command"].empty?
      panes << pane
      tab["panes"] = panes
    end

    def add_layout_tab(data)
      name = ask("Tab name (blank for unnamed): ")
      pane_name = ask("Root pane name: ")
      problem = layout_name_problem(data, pane_name)
      return say(problem) if problem

      pane = { "name" => pane_name, "command" => ask("Command (blank for a shell): ").to_s }
      pane.delete("command") if pane["command"].empty?
      tab = { "panes" => [ pane ] }
      tab["name"] = name unless name.to_s.empty?
      data["tabs"] << tab
    end

    def edit_layout_pane(data)
      tab, index, pane = choose_layout_pane(data)
      return unless pane
      return say("The agent pane is fixed.") if pane["name"] == "agent"

      old_name = pane["name"]
      name = ask("Name (#{old_name}): ")
      unless name.to_s.empty? || name == old_name
        problem = layout_name_problem(data, name)
        return say(problem) if problem

        pane["name"] = name
      end
      command = ask("Command (#{pane['command'] || 'shell'}; '-' clears): ")
      pane["command"] = command == "-" ? nil : command unless command.to_s.empty?
      pane.delete("command") if pane["command"].to_s.empty?
      if index.positive?
        earlier = Array(tab["panes"])[0...index]
        split = pane["split"] ||= { "of" => layout_pane(earlier.first)["name"], "direction" => "right" }
        say "Split from: #{earlier.map.with_index(1) { |entry, position| "#{position}=#{layout_pane(entry)['name']}" }.join(', ')}"
        source = ask("Pane number (#{split['of']}): ")
        split["of"] = layout_pane(earlier[source.to_i - 1])["name"] if source.to_i.positive? && earlier[source.to_i - 1]
        direction = ask("Direction right/down (#{split.fetch('direction', 'right')}): ")
        split["direction"] = direction unless direction.to_s.empty?
        ratio = ask("Ratio 0.1–0.9 (#{split['ratio'] || 'automatic'}; '-' clears): ")
        split["ratio"] = ratio.to_f unless ratio.to_s.empty? || ratio == "-"
        split.delete("ratio") if ratio == "-"
      end
      Array(tab["panes"])[(index + 1)..]&.each do |entry|
        split = layout_pane(entry)["split"]
        split["of"] = pane["name"] if split && split["of"] == old_name
      end
    end

    def delete_layout_pane(data)
      tab, index, pane = choose_layout_pane(data)
      return unless pane
      return say("The agent pane cannot be deleted.") if pane["name"] == "agent"
      return say("A tab's root pane cannot be deleted; delete the tab with [k] instead.") if index.zero?
      if Array(tab["panes"]).any? { |entry| layout_pane(entry).dig("split", "of") == pane["name"] }
        return say("Another pane splits from #{pane['name']}; move or delete that pane first.")
      end

      tab["panes"].delete_at(index)
    end

    def delete_layout_tab(data)
      tabs = Array(data["tabs"])
      return say("The first tab contains the agent and cannot be deleted.") if tabs.one?

      number = ask("Tab number to delete (2-#{tabs.length}): ").to_i
      return say("The first tab contains the agent and cannot be deleted.") if number == 1
      return say("No such tab.") unless number.between?(2, tabs.length)

      tabs.delete_at(number - 1)
    end

    def choose_layout_tab(tabs)
      return tabs.first if tabs.one?

      number = ask("Tab number (1-#{tabs.length}): ").to_i
      tab = tabs[number - 1] if number.positive?
      say("No such tab.") unless tab
      tab
    end

    def choose_layout_pane(data)
      reference = ask("Pane number (for example 1.2): ").to_s
      tab_number, pane_number = reference.split(".", 2).map(&:to_i)
      tab = Array(data["tabs"])[tab_number - 1] if tab_number.positive?
      entry = Array(tab&.fetch("panes", nil))[pane_number - 1] if tab && pane_number.positive?
      say("No such pane.") unless entry
      [ tab, pane_number - 1, entry && layout_pane(entry) ]
    end

    def layout_pane(entry) = entry == "agent" ? { "name" => "agent" } : entry

    # Caught as the name is typed, rather than on save, so nothing else typed
    # for the pane is wasted.
    def layout_name_problem(data, name)
      return "A pane needs a name." if name.to_s.empty?
      return "`agent` is the agent's own pane; give this one another name." if name == "agent"

      taken = Array(data["tabs"]).flat_map { |tab| Array(tab["panes"]).map { |entry| layout_pane(entry)["name"] } }
      "There is already a pane named #{name}." if taken.include?(name)
    end

    def edit_layout_yaml(data)
      Tempfile.create([ "paneyard-layout", ".yml" ]) do |file|
        file.write(YAML.dump(data).delete_prefix("---\n"))
        file.flush
        return data unless system(*editor_command, file.path)

        parsed = YAML.safe_load(File.read(file.path))
        problem = layout_shape_problem(parsed)
        if problem
          say "YAML was not applied: #{problem}"
          return data
        end

        parsed
      rescue Psych::Exception => error
        say "YAML was not applied: #{error.message}"
        data
      end
    end

    # Only the shape the builder itself needs; whether the layout is valid is
    # the server's call, on save.
    def layout_shape_problem(parsed)
      return "layout must have a `tabs:` list." unless parsed.is_a?(Hash) && parsed["tabs"].is_a?(Array) && parsed["tabs"].any?

      parsed["tabs"].each_with_index do |tab, index|
        return "tab #{index + 1} must be a mapping with a `panes:` list." unless tab.is_a?(Hash) && tab["panes"].is_a?(Array)
        unless tab["panes"].all? { |pane| pane == "agent" || (pane.is_a?(Hash) && pane["name"].is_a?(String)) }
          return "every pane in tab #{index + 1} must be `agent` or a mapping with a `name:`."
        end
      end
      nil
    end

    def editor_command
      command = [ @env["VISUAL"], @env["EDITOR"] ].find { |candidate| !candidate.to_s.empty? } || "vi"
      Shellwords.split(command)
    end

    # --- popups -------------------------------------------------------------

    def menu_ui
      heading "Paneyard"
      say "q  Hand off a task"
      say "r  Jobs and reports"
      say "o  Open a lobby"
      say "n  New workspace: start a project, or add an existing one"
      say "p  This job's report"
      say "x  Close this job"
      say "l  Job layout for this repository"
      say "s  Let your agents queue jobs"
      say ""

      case ask("Choose an action (Enter cancels): ")&.downcase
      when "q" then queue_ui
      when "r" then runs_ui
      when "o" then lobby_ui
      when "n" then project_ui
      when "p" then this_run_ui(:report)
      when "x" then this_run_ui(:close)
      when "l" then layout_ui
      when "s" then mcp_ui
      else say "Cancelled."
      end
    end

    # `workspace` (one project_ui just set up) skips finding the pane's: the
    # task then starts from that workspace's default branch, not this pane's.
    def queue_ui(client: nil, workspace: nil)
      client ||= connect!
      pane_driver, pane_model, pane_switch = pane_agent
      registered = false
      current_branch = nil
      unless workspace
        dir = context_dir
        raise Error, "herdr did not say which directory this pane is in." unless dir

        repository, current_branch = WorkspaceMatch.repository_of(dir)
        workspaces = client.workspaces
        workspace = WorkspaceMatch.workspace_for(workspaces, dir, repository:) ||
          register!(client, repository || dir).tap { |found| registered = !found.nil? }
        return unless workspace
      end

      default = current_branch || workspace.fetch("defaultBaseBranch")
      runners = Array(workspace["runners"])
      clear_screen
      say accent("PANEYARD  /  NEW RUN")
      say rule
      say "#{bold(workspace.fetch('name'))}  #{dim(workspace['repositoryPath'] || workspace['originUrl'].to_s)}"
      say dim("Registered as a new workspace; runs start from #{default} by default.") if registered
      say dim("Runs on #{remote.host}, from its own copy of the branch: push your commits there first.") if remote && runners.size < 2
      say ""
      say bold("Task")
      say dim("Describe the goal, constraints, and how to tell it worked.")
      say dim("Enter submits  ·  Shift-Enter adds a line  ·  Ctrl-C cancels")
      say ""
      task = read_task
      return say("Nothing queued.") if task.empty?

      base_branch = ask_base_branch(default, workspace.fetch("defaultBaseBranch"))
      runner = ask_runner(runners)
      driver = ask_driver(pane_driver)
      same_agent = driver == pane_driver
      model = ask_model(client, workspace, driver || "claude", same_agent ? pane_model : nil, same_agent ? pane_switch : nil)
      queued = queue_with_base_branch(client, task:, workspace:, base_branch:, driver:, model:, default:, runner:)
      return unless queued

      capacity = queued.fetch("capacity", {})
      agent = [ queued["driver"], queued["model"] ].compact.join(", ")
      on = " on #{queued['runner']}" if runner
      say ""
      say bold("Queued #{queued.fetch('runId')}#{on} from #{queued.fetch('baseBranch', base_branch || default)}#{" (#{agent})" unless agent.empty?}.")
      behind = queued.fetch("queuedBehind", 0)
      say "#{capacity['inFlight']} of #{capacity['limit']} sessions in use#{behind.positive? ? ", #{behind} queued ahead of it" : ''}. " \
        "Its herdr workspace opens when it starts."
      pause
    end

    # A mistyped base branch is the one queue error worth another try: asking
    # again keeps the task the operator just wrote.
    def queue_with_base_branch(client, task:, workspace:, base_branch:, driver:, model:, default:, runner: nil)
      loop do
        return client.queue(task:, workspace: workspace.fetch("name"), base_branch:, driver:, model:, **({ runner: } if runner))
      rescue PaneyardSandbox::McpClient::ToolError => error
        raise unless error.payload["error"] == "base_branch_invalid"

        say ""
        say error.payload["message"]
        base_branch = ask_base_branch(default, workspace.fetch("defaultBaseBranch"), again: true)
        if base_branch == :cancel
          say "Nothing queued."
          return pause
        end
      end
    end

    # The branch this pane is on, since that is what the operator is working
    # on (the workspace's default only on a detached HEAD), unless they name
    # another. Always sent explicitly: the server's own fallback is the
    # workspace default, not this pane's branch.
    def ask_base_branch(default, workspace_default, again: false)
      hint = default == workspace_default ? "" : "; workspace default: #{workspace_default}"
      hint += "; q cancels" if again
      answer = ask("Base branch (Enter for #{default}#{hint}): ")
      return :cancel if again && (answer.nil? || answer == "q")

      answer.nil? || answer.empty? ? default : answer
    end

    # Live lobbies first, by letter, then the jobs, by number.
    def runs_ui
      client = connect!
      loop do
        listed = client.runs
        lobbies = listed.map(&:first).select { |workspace| workspace.dig("lobby", "live") }.first(LOBBY_KEYS.size)
        entries = run_entries(listed)
        heading "Paneyard jobs"
        lobbies.each_with_index { |workspace, index| say lobby_line(LOBBY_KEYS[index], workspace) }
        say "" if lobbies.any?
        if entries.empty?
          say "No jobs yet. Use \"Hand off a task\" in a repository's pane."
        else
          entries.each_with_index { |(workspace, run), index| say run_line(index + 1, workspace, run) }
        end
        say ""
        choice = ask("Number for a job#{', a letter to go to a lobby' if lobbies.any?}, Enter to refresh, q to quit: ")
        case choice
        when nil, "q" then return
        when /\A\d+\z/
          workspace, run = entries[choice.to_i - 1]
          next say("No run #{choice}.") unless run
          return if run_screen(client, workspace, run.fetch("runId")) == :quit
        when /\A[a-p]\z/
          workspace = lobbies[LOBBY_KEYS.index(choice)]
          next say("No lobby #{choice}.") unless workspace

          return go_to(workspace.dig("lobby", "herdrWorkspace"), "The #{workspace.fetch('name')} lobby")
        end
      end
    end

    # A workspace's lobby: an agent on the repository's own checkout,
    # connected to Paneyard to queue jobs, read their reports and merge their
    # branches. Lists every workspace, Enter picking the one this pane is in;
    # goes to the lobby when it is already open, and otherwise opens it on
    # the branch the operator names (#123 being pull request 123's).
    def lobby_ui
      client = connect!
      workspaces = client.workspaces
      if workspaces.empty?
        say "No workspaces yet. Hand off a task from a repository's pane to register it."
        return pause
      end

      here = pane_workspace(workspaces)
      clear_screen
      say accent("PANEYARD  /  LOBBY")
      say rule
      say dim("An agent on a repository's own checkout, connected to Paneyard: hand off jobs, read their reports, merge them.")
      say ""
      workspaces.each_with_index { |candidate, index| say lobby_choice_line(index + 1, candidate, here: candidate == here) }
      say ""
      workspace = choose_lobby_workspace(workspaces, here)
      return say("Cancelled.") unless workspace

      say ""
      say "#{bold(workspace.fetch('name'))}  #{dim(workspace['repositoryPath'] || workspace['originUrl'].to_s)}"
      lobby = workspace["lobby"]
      if lobby && lobby["live"]
        say "Its lobby is open on #{lobby['branch']} (#{[ lobby['driver'], lobby['model'] ].compact.join(', ')})."
        return say("Cancelled.") if ask("Enter to go to it, q to cancel: ") != ""

        return go_to(lobby.fetch("herdrWorkspace"), "The #{workspace.fetch('name')} lobby")
      end

      say dim("Opening it on another branch switches the checkout, and only if it has no uncommitted changes.")
      say ""
      branch = ask_lobby_branch(workspace)
      return say("Cancelled.") unless branch

      open_lobby!(client, workspace, branch == :current ? nil : branch)
    rescue PaneyardSandbox::McpClient::ToolError => error
      say ""
      say error.payload["message"] || error.message
      pause
    end

    # Asks for the agent and model, then opens the workspace's lobby on
    # `branch` (nil: wherever its checkout is) and goes to it.
    def open_lobby!(client, workspace, branch)
      pane_driver, pane_model, pane_switch = pane_agent
      driver = ask_driver(pane_driver)
      same_agent = driver == pane_driver
      model = ask_model(client, workspace, driver || "claude", same_agent ? pane_model : nil, same_agent ? pane_switch : nil)
      say ""
      opened = waiting(branch ? "Opening the lobby on #{branch}…" : "Opening the lobby…") do
        client.open_lobby(workspace: workspace.fetch("name"), branch:, driver:, model:)
      end
      go_to(opened.fetch("herdrWorkspace"), "The #{workspace.fetch('name')} lobby")
    end

    # A new workspace: a project name for a brand-new project (or one already
    # on GitHub, which is cloned), or the path of an existing directory or
    # repository, set up with whatever it lacks (create_workspace). New
    # projects go in the projects directory, which there is no default for:
    # until it is set this asks for it first, and saves it (update_settings).
    # Afterwards, offers to hand off the first task or open the lobby.
    def project_ui
      client = connect!
      settings = client.settings
      clear_screen
      say accent("PANEYARD  /  NEW WORKSPACE")
      say rule
      say dim("A project name starts a new project in your projects directory, or clones it if it is already on GitHub.")
      say dim("A path (/…, ~/…, ./…) adds an existing directory or repository, doing only what it lacks: git init,")
      say dim("a first commit of a README and AGENTS.md (nothing else), the GitHub repository, a push.")
      say ""
      settings = ask_projects_dir(client) unless settings["projectsDir"]
      return say("Cancelled.") unless settings

      loop do
        say "Projects directory: #{settings.fetch('projectsDir')}"
        answer = ask("Project name, owner/name, or path (d changes the projects directory, q cancels): ")
        return say("Cancelled.") if answer.nil? || answer.empty? || answer == "q"

        if answer == "d"
          settings = ask_projects_dir(client, current: settings["projectsDir"]) || settings
          say ""
          next
        end

        target = project_target(answer)
        owner = target.delete(:owner) || ask_owner(settings)
        return say("Cancelled.") if owner == :cancel

        visibility = ask_visibility
        return say("Cancelled.") if visibility == :cancel

        say ""
        workspace = set_up_project(client, **target, owner:, visibility:)
        return after_project(client, workspace) if workspace
        return if workspace == false

        say ""
      end
    end

    # nil cancels; otherwise the settings with the directory saved. Here (not
    # remote mode) it is PANEYARD_PROJECTS_DIR in the plugin's .env, so it is
    # saved there and Paneyard restarted to take it; against another
    # machine's Paneyard it is saved there with update_settings.
    def ask_projects_dir(client, current: nil)
      say "Where do new projects go? No projects directory is set yet." unless current
      loop do
        answer = ask("Projects directory, e.g. ~/Source (#{current ? 'Enter keeps it' : 'q cancels'}): ")
        return nil if answer.nil? || answer == "q" || (answer.empty? && current)
        next if answer.empty?

        unless remote
          EnvFile.set(paths.env_file, "PANEYARD_PROJECTS_DIR", expand_path(answer))
          say dim("Restarting Paneyard to use it…")
          restarted = connect!
          return restarted.settings.tap { |saved| say "Saved: new projects go in #{saved.fetch('projectsDir')}." }
        end

        begin
          return client.update_projects_dir(expand_path(answer)).tap { |saved| say "Saved: new projects go in #{saved.fetch('projectsDir')}." }
        rescue PaneyardSandbox::McpClient::ToolError => error
          problems(error).each { |problem| say problem }
        end
      end
    end

    def ask_owner(settings)
      default = settings["defaultGithubOwner"] || "your gh account"
      answer = ask("GitHub owner (Enter for #{default}; q cancels): ")
      return :cancel if answer.nil? || answer == "q"

      answer.empty? ? nil : answer
    end

    def ask_visibility
      loop do
        answer = ask("Visibility of a new GitHub repository: private, public, internal (Enter for private; q cancels): ")
        return :cancel if answer.nil? || answer == "q"
        return nil if answer.empty?
        return answer if %w[private public internal].include?(answer)

        say "#{answer} is not a visibility."
      end
    end

    # { path: } for anything that looks like a path, { owner:, name: } for
    # owner/name, else { name: }.
    def project_target(answer)
      return { path: expand_path(answer) } if answer.start_with?("/", "~", ".")

      owner, name = answer.split("/", 2)
      name && !name.empty? && !name.include?("/") ? { owner:, name: } : { name: answer }
    end

    # ~ and ./ against this machine, and the pane's directory.
    def expand_path(path)
      File.expand_path(path, context_dir || Dir.pwd)
    end

    # The workspace; nil to ask again (it found problems and changed
    # nothing); false when it stopped part way, having said what exists.
    def set_up_project(client, owner:, visibility:, name: nil, path: nil)
      waiting("Setting up #{name || path}…") { client.create_workspace(name:, path:, owner:, visibility:) }
    rescue PaneyardSandbox::McpClient::ToolError => error
      say ""
      if error.payload["error"] == "workspace_invalid"
        say "Nothing was done. To fix it:"
        problems(error).each_with_index { |problem, index| say "#{index + 1}. #{problem}" }
        say ""
        say "Try again, or q to cancel."
        return nil
      end

      say error.payload["message"] || error.message
      pause
      false
    end

    def problems(error)
      listed = Array(error.payload["problems"]).filter_map { |problem| problem["message"] }
      listed.empty? ? [ error.payload["message"] || error.message ] : listed
    end

    def after_project(client, workspace)
      steps = Array(workspace["steps"])
      say ""
      say bold("#{workspace.fetch('name')} is ready")
      say "#{workspace.fetch('repositoryPath')}, jobs start from #{workspace.fetch('defaultBaseBranch')}."
      say workspace["githubUrl"] if workspace["githubUrl"]
      say dim("Done: #{steps.empty? ? 'nothing needed doing, it was registered as it was' : steps.map { |step| step.tr('_', ' ') }.join(', ')}.")
      Array(workspace["notes"]).each { |note| say note }
      say ""
      say "q  Hand off its first task"
      say "o  Open its lobby"
      case ask("Choose (Enter closes): ")&.downcase
      when "q" then queue_ui(client:, workspace:)
      when "o" then open_lobby!(client, workspace, nil)
      end
    end

    # The workspace this pane's directory is in, if any.
    def pane_workspace(workspaces)
      dir = context_dir
      return unless dir

      repository, _branch = WorkspaceMatch.repository_of(dir)
      WorkspaceMatch.workspace_for(workspaces, dir, repository:)
    end

    def lobby_choice_line(number, workspace, here:)
      branch = checkout_branch(workspace)
      lobby = workspace["lobby"]
      state = if lobby && lobby["live"]
        "lobby open on #{lobby['branch']} (#{lobby['driver']})"
      elsif remote
        "on #{remote.host}"
      else
        "on #{branch || 'a detached HEAD'}"
      end
      format("%3d  %-20s  %s%s", number, workspace.fetch("name")[0, 20], state, here ? dim("  (this pane)") : "")
    end

    def choose_lobby_workspace(workspaces, here)
      loop do
        answer = ask("Workspace number#{", Enter for #{here.fetch('name')}" if here}, q cancels: ")
        return nil if answer.nil? || answer == "q"
        return here if answer.empty? && here

        chosen = workspaces[answer.to_i - 1] if answer.match?(/\A\d+\z/) && answer.to_i.positive?
        return chosen if chosen

        say "No workspace #{answer}." unless answer.empty?
      end
    end

    # Enter keeps the checkout on the branch it has checked out (:current,
    # which the server reads for itself); otherwise the branch the operator
    # names, or #123 for pull request 123's head branch. nil cancels.
    def ask_lobby_branch(workspace)
      current = checkout_branch(workspace)
      stay = current ? "stay on #{current}" : "stay where it is"
      loop do
        answer = ask("Branch, or #number for a pull request (Enter to #{stay}; q cancels): ")
        return nil if answer.nil? || answer == "q"
        return :current if answer.empty?
        return answer unless (number = answer[/\A#(\d+)\z/, 1])

        branch = pull_request_branch(workspace, number)
        return branch if branch
      end
    end

    # The branch the workspace's checkout is on; nil on a detached HEAD, or
    # when Paneyard runs elsewhere and the checkout that counts is over there.
    def checkout_branch(workspace)
      return if remote

      _repository, branch = WorkspaceMatch.repository_of(workspace.fetch("repositoryPath"))
      branch
    end

    # A pull request's head branch, from gh in the repository; nil, having
    # said why, when gh can't say or the branch is on a fork rather than
    # origin, where the lobby could not fetch it.
    def pull_request_branch(workspace, number)
      result = run_command("gh", "pr", "view", number, "--json", "headRefName,isCrossRepository",
        chdir: workspace.fetch("repositoryPath"))
      unless result[:success]
        say "Could not look up pull request ##{number} with gh: #{result[:error].strip}"
        return nil
      end

      pull_request = JSON.parse(result[:output])
      if pull_request["isCrossRepository"]
        say "Pull request ##{number} is from a fork; the lobby can only open a branch origin has."
        return nil
      end

      say dim("Pull request ##{number} is #{pull_request.fetch('headRefName')}.")
      pull_request.fetch("headRefName")
    rescue JSON::ParserError, KeyError
      say "gh did not say which branch pull request ##{number} is."
      nil
    end

    # The report and close actions, for the run whose herdr workspace the
    # action was invoked in.
    def this_run_ui(mode)
      client = connect!
      if remote
        say "Jobs run in #{remote.host}'s herdr, so this one can't be told from here. Pick it from the list."
        return runs_ui
      end

      workspace, run = WorkspaceMatch.run_in_herdr_workspace(client.runs, herdr_workspace_id)
      unless run
        say "This herdr workspace is not a Paneyard job's."
        return mode == :report ? runs_ui : pause
      end

      if mode == :report
        return run_screen(client, workspace, run.fetch("runId")) == :back ? runs_ui : nil
      end

      close!(client, workspace, client.run(run.fetch("runId"), workspace: workspace.fetch("name")))
      pause
    end

    def mcp_ui
      setup_projects_dir
      connect!
      configure_mcp_clients("#{@url}/mcp/admin", yes: false)
      pause
    end

    # `paneyard setup [--yes]`: mcp_ui from a shell, with no herdr. Starts
    # Paneyard if need be, then the same plan, question and changes; --yes
    # answers the question (and keeps the projects directory as it is).
    # Returns 1 when a client could not be configured.
    def setup(args)
      unknown = args - %w[--yes -y]
      raise Error, "usage: paneyard setup [--yes]" if unknown.any?

      yes = args.any?
      setup_projects_dir unless yes
      connect!
      configure_mcp_clients("#{@url}/mcp/admin", yes:) ? 0 : 1
    end

    # Registers Paneyard's MCP endpoint with each agent CLI on this PATH at
    # user scope: first what each has now and what would change, then (unless
    # yes) one question, then the changes. Returns false when one failed.
    def configure_mcp_clients(url, yes:)
      heading "Connect coding agents to Paneyard"
      say "Paneyard's MCP endpoint is #{bold(url)}"
      say ""
      clients = mcp_clients.select { |client| executable?(client.fetch(:executable)) }
      if clients.empty?
        say "No supported agent CLIs were found on this PATH."
        show_manual_mcp_commands(url)
        return true
      end

      plans = clients.map { |client| [ client, mcp_plan(client, url) ] }
      plans.each { |client, plan| say describe_mcp_plan(client, plan, url) }
      pending = plans.select { |_client, plan| %i[add update].include?(plan.fetch(:action)) }
      say ""
      if pending.empty?
        say dim("Nothing to change.")
        show_skill_command
        return plans.none? { |_client, plan| plan.fetch(:action) == :error }
      end

      unless yes
        answer = ask("Configure Paneyard MCP integrations? [Y/n] ")
        unless answer.nil? || answer.empty? || answer.downcase == "y"
          say "No configuration changed."
          show_manual_mcp_commands(url)
          return true
        end
      end

      results = pending.map { |client, plan| configure_mcp_client(client, plan, url) }
      say ""
      say dim("New agent sessions will have Paneyard's tools. This setup is safe to run again.")
      show_skill_command
      results.all? && plans.none? { |_client, plan| plan.fetch(:action) == :error }
    end

    # What setting a client up would do: :current (already this URL), :add,
    # :update (a user-scope entry with another URL), :foreign (an entry in
    # another scope, left alone) or :error (its CLI could not be read).
    def mcp_plan(client, url)
      existing = existing_mcp(client)
      return { action: :add } unless existing
      return { action: :current } if existing.fetch(:url) == url
      return { action: :foreign, existing: } if existing[:scope] && existing.fetch(:scope) != :user

      { action: :update, existing: }
    rescue StandardError => error
      { action: :error, message: error.message }
    end

    def describe_mcp_plan(client, plan, url)
      label = client.fetch(:label)
      case plan.fetch(:action)
      when :current then "✓ Paneyard MCP already configured for #{label}"
      when :add then "✓ #{label} detected: will add \"paneyard\" (user scope) → #{url}"
      when :update then "✓ #{label} detected: will update \"paneyard\" from #{plan.dig(:existing, :url)} → #{url}"
      when :foreign then "✗ #{label} has a non-user \"paneyard\" entry; left it unchanged."
      when :error then "✗ Could not inspect or configure #{label}: #{plan.fetch(:message)}"
      end
    end

    DEFAULT_PROJECTS_DIR = "~/Source"

    # Where this machine clones workspaces it has no checkout of and puts new
    # projects: PANEYARD_PROJECTS_DIR in the plugin's .env, asked for here
    # (default ~/Source; the directory may well exist already). Not asked in
    # remote mode without a runner here, when no job runs on this machine.
    # A change applies when the daemon next starts, which the next action
    # does, since the .env changed.
    def setup_projects_dir
      return if remote && !remote.runner?

      current = projects_dir_setting
      heading "Projects directory"
      say "Where this machine clones a workspace it has no checkout of (as <directory>/<workspace>) when a job"
      say "runs here, and where new projects go. It may already exist; an existing clone there is reused."
      answer = ask("Projects directory (Enter for #{current || DEFAULT_PROJECTS_DIR}): ")
      return if answer.nil?

      return say(dim("Kept the default, #{DEFAULT_PROJECTS_DIR}.\n")) if answer.empty? && current.nil?

      chosen = answer.empty? ? current : answer
      chosen = File.expand_path(chosen) unless chosen.start_with?("~")
      if chosen == current
        say dim("Kept #{chosen}.")
      else
        EnvFile.set(paths.env_file, "PANEYARD_PROJECTS_DIR", chosen)
        say "Saved #{chosen} to #{paths.env_file}."
      end
      say ""
    end

    def projects_dir_setting
      settings, = EnvFile.load(paths.env_file)
      value = settings["PANEYARD_PROJECTS_DIR"].to_s.strip
      value.empty? ? nil : value
    end

    # skills/paneyard teaches an agent to queue well. Linked rather than
    # copied, so it follows the plugin's own updates; setup prints the command
    # rather than writing into the agent's own configuration.
    def show_skill_command
      say ""
      say "To teach Claude Code how to hand off jobs well, link Paneyard's skill:"
      say "  mkdir -p ~/.claude/skills && ln -sfn #{File.join(paths.app_root, 'skills', 'paneyard')} ~/.claude/skills/paneyard"
    end

    def mcp_clients
      [
        { id: :claude, label: "Claude Code", executable: "claude" },
        { id: :codex, label: "Codex", executable: "codex" }
      ]
    end

    def configure_mcp_client(client, plan, url)
      existing = plan[:existing]
      if existing
        removed = remove_mcp(client)
        unless removed.fetch(:success)
          detail = removed.fetch(:error).lines.last&.strip
          say "✗ Could not update #{client.fetch(:label)} because its existing entry could not be removed" \
            "#{detail.to_s.empty? ? '.' : ": #{detail}"}"
          return false
        end
      end
      result = add_mcp(client, url)
      if result.fetch(:success)
        say "✓ Paneyard MCP configured for #{client.fetch(:label)}"
        return true
      end

      rollback = add_mcp(client, existing.fetch(:url)) if existing
      detail = result.fetch(:error).lines.last&.strip
      message = "✗ Could not configure #{client.fetch(:label)}#{detail.to_s.empty? ? '' : ": #{detail}"}"
      message += rollback&.fetch(:success) ? " (restored its previous entry)." : "."
      say message
      false
    rescue StandardError => error
      say "✗ Could not inspect or configure #{client.fetch(:label)}: #{error.message}"
      false
    end

    def existing_mcp(client)
      case client.fetch(:id)
      when :claude
        result = run_command("claude", "mcp", "get", "paneyard")
        return unless result.fetch(:success)

        scope = result.fetch(:output)[/Scope:\s+([^\n]+)/, 1]
        url = result.fetch(:output)[/URL:\s+(\S+)/, 1]
        raise Error, "Claude Code returned an unrecognized MCP entry" unless url

        { url:, scope: scope&.start_with?("User") ? :user : :other }
      when :codex
        result = run_command("codex", "mcp", "get", "paneyard", "--json")
        return unless result.fetch(:success)

        url = JSON.parse(result.fetch(:output)).dig("transport", "url")
        raise Error, "Codex returned an unrecognized MCP entry" unless url

        { url:, scope: :user }
      end
    end

    def add_mcp(client, url)
      case client.fetch(:id)
      when :claude then run_command("claude", "mcp", "add", "--transport", "http", "-s", "user", "paneyard", url)
      when :codex then run_command("codex", "mcp", "add", "paneyard", "--url", url)
      end
    end

    def remove_mcp(client)
      argv = [ client.fetch(:executable), "mcp", "remove" ]
      argv += [ "-s", "user" ] if client.fetch(:id) == :claude
      run_command(*argv, "paneyard")
    end

    def show_manual_mcp_commands(url)
      say ""
      say "Manual setup:"
      say "  claude mcp add --transport http -s user paneyard #{url}"
      say "  codex mcp add paneyard --url #{url}"
      show_skill_command
    end

    def run_command(*argv, **options)
      stdout, stderr, status = Open3.capture3(*argv, **options)
      { success: status.success?, output: stdout, error: stderr.empty? ? stdout : stderr }
    rescue SystemCallError => error
      { success: false, output: "", error: error.message }
    end

    # A run's detail and newest report. Returns :quit to leave the popup.
    def run_screen(client, workspace, run_id)
      loop do
        run = client.run(run_id, workspace: workspace.fetch("name"))
        session = run["session"] || {}
        live = session["live"]
        heading "#{run.fetch('runId')} · #{run.fetch('status')}#{" · agent #{session['agentStatus']}" if live && session['agentStatus']}"
        say dim("#{workspace.fetch('name')} · #{[ run['driver'], run['model'] ].compact.join(' ')} · #{run['branch'] || 'no branch yet'} from #{run['baseBranch']}")
        say dim("Follow-up of #{run['parentRunId']}") if run["parentRunId"]
        say dim("Follow-ups: #{run['followUpRunIds'].join(', ')}") if Array(run["followUpRunIds"]).any?
        say dim("After: #{run['after'].join(', ')}") if Array(run["after"]).any?
        say run.dig("dependencies", "reason") if run.dig("dependencies", "reason")
        say dim(run["worktree"]) if run["worktree"]
        say "Launch error: #{run['launchError']}" if run["launchError"]
        show_command(run["command"]) if run["kind"] == "command"
        say run["stopReason"] if run["stopReason"]
        # A headless job lives in a named herdr session of its own, which a
        # herdr pane cannot attach to (herdr refuses to nest): say how.
        attach = session["attach"]
        if attach
          say "Headless: attach from a terminal outside herdr with `#{attach['command']}`; ctrl+b q detaches and leaves it running."
          say dim(attach["note"]) if attach["note"]
        end
        show_report(run)
        say ""
        options = []
        options << "f to go to its herdr workspace" if live && session["herdrWorkspace"] && !attach && run["kind"] != "command"
        options << "c to close its session" if live && run["kind"] != "command"
        options << "o to reopen its session" if run["reopenable"]
        move_to = Array(run["moveTo"])
        options << (move_to.one? ? "m to move it to #{move_to.first}" : "m to move it to another runner") if move_to.any?
        waiting = %w[waiting blocked].include?(run.dig("dependencies", "state"))
        options << "s to start it without waiting" if waiting
        cancellable = (run["status"] == "queued" && !live) || (live && run["kind"] == "command")
        options << "x to cancel it" if cancellable
        options += [ "r to re-read", "b back", "q quit" ]
        case ask("#{options.join(', ')}: ")
        when nil, "q" then return :quit
        when "b" then return :back
        when "f"
          next unless live && session["herdrWorkspace"] && !attach

          go_to(session["herdrWorkspace"], "Job #{run.fetch('runId')}")
          return :quit
        when "c"
          next unless live

          close!(client, workspace, run)
          pause
          return :quit
        when "o"
          next unless run["reopenable"]

          reopen!(client, workspace, run)
          pause
          return :quit
        when "m"
          next unless move_to.any?

          move!(client, workspace, run, move_to)
          pause
          return :quit
        when "s"
          next unless waiting

          release!(client, workspace, run)
          pause
          return :quit
        when "x"
          next unless cancellable

          cancel!(client, workspace, run)
          pause
          return :quit
        end
      end
    end

    def show_report(run)
      checkpoint = Array(run["checkpoints"]).last
      unless checkpoint
        say ""
        say dim("No report yet.")
        return
      end

      text = "#{checkpoint['outcome']&.upcase} report, #{checkpoint['at']}\n\n#{checkpoint['summary']}"
      rows = (IO.console&.winsize&.first || 24)
      if text.lines.count > rows - 8 && executable?("less") && @out.tty?
        Tempfile.create([ "paneyard-report", ".md" ]) do |file|
          file.write(text)
          file.flush
          system("less", "-R", "-P", "Report (q to go back)", file.path)
        end
        say ""
        say dim("(report shown in less)")
      else
        say ""
        say text
      end
    end

    def close!(client, workspace, run)
      say ""
      say "Closing the session quits its agent and closes its herdr workspace. Its worktree is removed only if its"
      say "work is saved (in #{run['baseBranch'] || 'its base branch'}, or pushed)."
      return say("Left it running.") unless ask("Close #{run.fetch('runId')}'s session? [y/N] ")&.downcase == "y"

      closed = client.close(run.fetch("runId"), workspace: workspace.fetch("name"))
      say bold("Closed. Run #{closed.fetch('status')}.")
      case closed["worktree"]
      when "removed" then say "Removed its worktree #{closed['worktreeName']} (the branch is kept)."
      when "kept" then say "Kept its worktree #{closed['worktreeName']}: it has uncommitted or unpushed work."
      else say "Could not check its worktree: #{closed['worktreeError']}"
      end
    end

    def reopen!(client, workspace, run)
      say ""
      say "Reopening queues the run again for a new session on #{run['branch'] || 'a new branch'}, resuming its agent's"
      say "conversation if it can, and otherwise starting fresh with its task and newest report."
      return say("Left it closed.") unless ask("Reopen #{run.fetch('runId')}'s session? [y/N] ")&.downcase == "y"

      reopened = client.reopen(run.fetch("runId"), workspace: workspace.fetch("name"))
      worktree = { "kept" => "in its kept worktree", "recreated" => "in a worktree made again from its branch" }
      say bold("Reopened. Run #{reopened.fetch('status')}#{", #{worktree[reopened['worktree']]}" if worktree[reopened['worktree']]}.")
      capacity = reopened.fetch("capacity", {})
      behind = reopened.fetch("queuedBehind", 0)
      say "#{capacity['inFlight']} of #{capacity['limit']} sessions in use#{behind.positive? ? ", #{behind} queued ahead of it" : ''}. " \
        "Its herdr workspace opens when it starts."
    rescue PaneyardSandbox::McpClient::ToolError => error
      say error.payload["message"] || error.message
    end

    # Move to <runner>: move_run carries the branch, uncommitted changes and
    # transcripts to that runner and reopens the run there.
    def move!(client, workspace, run, destinations)
      to = destinations.one? ? destinations.first : ask_destination(destinations)
      return say("Left it where it is.") unless to

      working = run.dig("session", "live") && run.dig("session", "status") == "running"
      say ""
      say "Moving closes its session#{' (it is still working: this stops it mid-turn)' if working}, carries its branch, " \
        "uncommitted changes, untracked files"
      say "and transcripts to #{to}'s checkout, and reopens it there. Nothing is committed or pushed. Its worktree on " \
        "#{run['runner']} is kept unless its work is saved."
      say dim("Resuming its conversation on another machine is not verified; if it cannot, it starts fresh with its report.")
      return say("Left it where it is.") unless ask("Move #{run.fetch('runId')} to #{to}? [y/N] ")&.downcase == "y"

      moved = client.move(run.fetch("runId"), workspace: workspace.fetch("name"), to_runner: to, force: working)
      say bold("Moved to #{moved.fetch('runner')}: #{moved['worktree']}.")
      left = moved.fetch("sourceWorktree", {})
      case left["state"]
      when "removed" then say "Its worktree on #{moved['from']} was removed (its work was saved)."
      when "kept" then say "Kept its worktree on #{moved['from']}, #{left['path']}: it has uncommitted or unpushed work."
      when "error" then say "Could not check its worktree on #{moved['from']}: #{left['error']}"
      end
      say(moved["reopened"] ? "Reopened: it starts when a slot frees." : "Not reopened: #{moved['reopenError']}")
    rescue PaneyardSandbox::McpClient::ToolError => error
      say error.payload["message"] || error.message
    end

    def ask_destination(destinations)
      destinations.each_with_index { |name, index| say dim(format("%3d  %s", index + 1, name)) }
      answer = ask("Move to (a number or name; Enter to cancel): ").to_s
      return destinations[answer.to_i - 1] if answer.match?(/\A\d+\z/) && answer.to_i.positive?

      destinations.find { |name| name == answer }
    end

    def release!(client, workspace, run)
      say ""
      say "It then starts when a slot frees, from #{run['baseBranch']} as it is, without #{run['after'].join(', ')}'s work."
      return say("Left it waiting.") unless ask("Start #{run.fetch('runId')} without waiting? [y/N] ")&.downcase == "y"

      client.release(run.fetch("runId"), workspace: workspace.fetch("name"))
      say bold("Released. It starts when a slot frees.")
    rescue PaneyardSandbox::McpClient::ToolError => error
      say error.payload["message"] || error.message
    end

    # A command session's state, log tail, port and out files (get_run's
    # command).
    def show_command(command)
      return unless command

      say bold("Command: #{command['command']}")
      say dim("at #{command['ref']}#{" (#{command['commit'][0, 12]})" if command['commit']} · #{command['state']}" \
        "#{" · exit #{command['exitStatus']}" unless command['exitStatus'].nil?}#{" · port #{command['port']}" if command['port']}")
      say dim("Out files: #{command['outFiles'].map { |file| file['path'] }.join(', ')}") if Array(command["outFiles"]).any?
      say dim(command["logTail"].to_s.lines.last(10).join.rstrip) unless command["logTail"].to_s.strip.empty?
    end

    def cancel!(client, workspace, run)
      say ""
      if run["kind"] == "command" && run.dig("session", "live")
        return say("Left it running.") unless ask("Stop #{run.fetch('runId')} and everything it started? [y/N] ")&.downcase == "y"

        cancelled = client.cancel(run.fetch("runId"), workspace: workspace.fetch("name"))
        return say(bold("Stopped. Run #{cancelled.fetch('status')}."))
      end
      say "Cancelling takes it out of the queue: it never starts, and runs queued after it show as blocked."
      say "Reopening it later queues it again."
      return say("Left it queued.") unless ask("Cancel #{run.fetch('runId')}? [y/N] ")&.downcase == "y"

      cancelled = client.cancel(run.fetch("runId"), workspace: workspace.fetch("name"))
      say bold("Cancelled. Run #{cancelled.fetch('status')}.")
    rescue PaneyardSandbox::McpClient::ToolError => error
      say error.payload["message"] || error.message
    end

    # In remote mode, a repository PANEYARD_REMOTE_PATHS does not map to the
    # other machine is registered on this machine's runner, when there is
    # one: it exists only here, and other runners clone it when they need it.
    def register!(client, path)
      say "#{path} is not in a Paneyard workspace yet. Registering it…"
      runner = remote.runner_name if remote&.runner? && remote.to_remote(path) == path
      workspace = runner ? client.register(path:, runner:) : client.register(path:)
      say "Registered #{workspace.fetch('name')} (#{workspace['repositoryPath'] || path}), whose runs start from " \
        "#{workspace.fetch('defaultBaseBranch')} by default."
      say ""
      workspace
    rescue PaneyardSandbox::McpClient::ToolError => error
      problems = Array(error.payload["problems"]).filter_map { |problem| problem["message"] }
      say ""
      if problems.empty?
        say error.payload["message"] || error.message
      else
        say "Paneyard can't use this as a workspace yet. Nothing was changed. To fix it:"
        problems.each_with_index { |problem, index| say "#{index + 1}. #{problem}" }
        say ""
        say "Then queue the task again."
      end
      pause
      nil
    end

    def run_entries(listed)
      listed.flat_map { |workspace, listed| listed.fetch("runs").map { |run| [ workspace, run ] } }
        .sort_by { |_workspace, run| run.fetch("runId") }.reverse.first(40)
    end

    def lobby_line(key, workspace)
      lobby = workspace.fetch("lobby")
      format("  %s  lobby  %-14s  %-8s  %s", key, workspace.fetch("name")[0, 14], lobby["driver"], lobby["branch"])
    end

    # A follow-up -- a run started from another run's branch -- shows its
    # parent's short id after its own: `22da ↳7efb`.
    def run_line(number, workspace, run)
      width = IO.console&.winsize&.last || 100
      session = run["session"] || {}
      waiting = run.dig("dependencies", "state")
      state =
        if session["live"] && session["agentStatus"] then "#{run['status']}/#{session['agentStatus']}"
        elsif waiting && waiting != "met" then "#{run['status']}/#{waiting}"
        else run["status"]
        end
      parent = run["parentRunId"] ? "↳#{run['parentRunId'][-4..]}" : ""
      line = format("%3d  %-4s %-5s  %-18s  %-8s  %-14s  ", number, run.fetch("runId")[-4..], parent, state, run["driver"],
        workspace.fetch("name")[0, 14])
      line + run["task"].to_s.lines.first.to_s.strip[0, [ width - line.length - 1, 10 ].max]
    end

    def read_task
      return read_task_lines unless @in.tty? && @out.tty? && @in.respond_to?(:getch)

      read_task_keys
    end

    # In raw mode Enter and Shift-Enter remain distinct. Most macOS terminals
    # send CR for Enter and LF for Shift-Enter; terminals using the Kitty
    # keyboard protocol send CSI 13;2u for Shift-Enter instead.
    def read_task_keys
      task = +""
      # Keep an anchor immediately above the composer. Repainting from it is
      # what makes deletion work across both explicit newlines and terminal
      # line wrapping; cursor-relative "backspace, space, backspace" does not.
      @out.print("\e[s")
      repaint_task(task)
      @out.flush
      @in.raw do
        loop do
          key = @in.getch
          case key
          when "\r"
            # Raw mode: a bare newline would leave the next prompt mid-line.
            @out.print("\r\n")
            break
          when "\n"
            task << "\n"
            repaint_task(task)
          when "\u0003"
            raise Interrupt
          when "\u007f", "\b"
            next if task.empty?

            task.chop!
            repaint_task(task)
          when "\e"
            sequence = read_escape_sequence
            if sequence == "[13;2u"
              task << "\n"
              repaint_task(task)
            end
          else
            task << key
            repaint_task(task)
          end
          @out.flush
        end
      end
      task.strip
    end

    def repaint_task(task)
      @out.print("\e[u\e[J")
      task.split("\n", -1).each_with_index do |line, index|
        @out.print("\r\n") if index.positive?
        @out.print(accent("› "), line)
      end
    end

    def read_escape_sequence
      sequence = +""
      while IO.select([ @in ], nil, nil, 0.01)
        character = @in.getch
        sequence << character
        break if character.match?(/[A-Za-z~]/)
      end
      sequence
    end

    def read_task_lines
      lines = []
      while (line = @in.gets)
        break if line.strip.empty? && lines.any?
        next if line.strip.empty?

        lines << line.chomp
      end
      lines.join("\n").strip
    end

    # Enter keeps the agent the operator is using in this pane; with none
    # there, the server's default (claude).
    # The machine to run it on, asked only when the workspace is checked out
    # on more than one runner (list_workspaces' runners); nil leaves it to the
    # server. Enter picks this machine's: the local runner, or for a
    # remote-mode plugin, the runner this machine is.
    def ask_runner(runners)
      return if runners.size < 2

      names = runners.map { |runner| runner.fetch("name") }
      mine = this_machines_runner(runners)
      runners.each_with_index do |runner, index|
        say dim(format("%3d  %s%s", index + 1, runner.fetch("name"), runner["name"] == mine ? "  (this machine)" : ""))
      end
      loop do
        answer = ask("Runner (Enter for #{mine}; or a number or name): ")
        choice = if answer.nil? || answer.empty?
          mine
        elsif answer.match?(/\A\d+\z/) && answer.to_i.positive?
          names[answer.to_i - 1]
        else
          names.find { |name| name == answer }
        end
        if choice
          say dim("Runs on #{choice}, from its own copy of the branch: push your commits there first.") if choice != mine
          picked = runners.find { |runner| runner["name"] == choice }
          say dim("#{choice} has no checkout yet: it clones the repository into its projects directory first.") if picked && picked["checkedOut"] == false
          return choice
        end

        say "No runner #{answer}."
      end
    end

    # In local mode, the local runner. In remote mode, the remote runner
    # named PANEYARD_RUNNER_NAME in the plugin's .env, else the one named
    # after this host, else the only remote one there is.
    def this_machines_runner(runners)
      local = runners.find { |runner| runner["kind"] == "local" } || runners.first
      return local.fetch("name") unless remote

      others = runners.reject { |runner| runner["kind"] == "local" }
      settings, = EnvFile.load(paths.env_file)
      host = Socket.gethostname.to_s
      wanted = [ settings["PANEYARD_RUNNER_NAME"].to_s.strip, host, host.split(".").first ].reject(&:empty?)
      found = wanted.lazy.filter_map { |name| others.find { |runner| runner["name"] == name } }.first
      found ||= others.first if others.one?
      (found || local).fetch("name")
    end

    def ask_driver(pane_driver)
      loop do
        answer = ask("Agent: #{DRIVERS.join(', ')} (Enter for #{pane_driver ? "#{pane_driver}, this pane's" : 'claude'}): ")
        return pane_driver if answer.nil? || answer.empty?
        return answer if DRIVERS.include?(answer)

        say "Not one of #{DRIVERS.join(', ')}."
      end
    end

    # Enter keeps this pane's model when the run uses this pane's agent, and
    # otherwise leaves it to the server (the driver's default model). A number
    # picks from what the CLI offers; anything else is taken as a model id.
    def ask_model(client, workspace, driver, pane_model, pane_switch = nil)
      listed = begin
        client.models(driver, workspace: workspace.fetch("name"))
      rescue Client::Error
        {}
      end
      models = Array(listed["models"])
      pane_model = switched_model(models, pane_switch) || pane_model
      choices = models.first(MODEL_CHOICES_SHOWN)
      choices.each_with_index { |choice, index| say dim(format("%3d  %s", index + 1, choice["label"] || choice["id"])) }
      default = if pane_model
        "#{pane_model}, this pane's"
      else
        listed["defaultModel"] ? "#{listed['defaultModel']}, the default" : "#{driver}'s own default"
      end
      loop do
        answer = ask("Model (Enter for #{default}#{'; or a number' if choices.any?}; or a model id): ")
        return pane_model if answer.nil? || answer.empty?
        return answer unless answer.match?(/\A\d+\z/)

        choice = choices[answer.to_i - 1] if answer.to_i.positive?
        return choice["id"] if choice

        say "No model #{answer}."
      end
    end

    # A /model switch is logged by display name ("Opus 5"); the id is the one
    # whose label is that name (ModelDiscovery labels are "Name — id").
    def switched_model(models, name)
      return unless name

      models.find { |model| [ model["id"], model["label"], model["label"].to_s.split(" — ").first ].include?(name) }&.fetch("id")
    end

    # The agent herdr sees in the focused pane and the model it is on: what
    # the operator is working with there, so what a run queued from it
    # defaults to. [driver, model id, display name of a /model switch not
    # yet answered on].
    def pane_agent
      driver = context["focused_pane_agent"]
      return [ nil, nil, nil ] unless DRIVERS.include?(driver)

      logged = SessionModel.for(driver, pane_session_id(driver), env: @env)
      [ driver, logged&.id || command_line_model(driver), logged&.switched_to ]
    end

    # The CLI's own session id, which herdr reports for the pane's agent.
    def pane_session_id(driver)
      pane = context["focused_pane_id"]
      return unless pane.is_a?(String) && !pane.empty?

      session = herdr_json("agent", "get", pane)&.dig("result", "agent", "agent_session")
      session["value"] if session.is_a?(Hash) && session["agent"] == driver && session["kind"] == "id"
    end

    def command_line_model(driver)
      pane = context["focused_pane_id"]
      return unless pane.is_a?(String) && !pane.empty?

      info = herdr_json("pane", "process-info", "--pane", pane)&.dig("result", "process_info") || {}
      Array(info["foreground_processes"]).each do |process|
        argv = Array(process["argv"]).map(&:to_s)
        # `claude ...`, or an interpreter running it (`node .../codex ...`).
        start = argv.first(2).index { |arg| File.basename(arg) == driver }
        return model_flag(driver, argv.drop(start + 1)) if start
      end
      nil
    end

    def model_flag(driver, args)
      args.each_with_index do |arg, index|
        MODEL_FLAGS.fetch(driver).each do |flag|
          return args[index + 1] if arg == flag
          return arg.delete_prefix("#{flag}=") if arg.start_with?("#{flag}=")
        end
        if driver == "codex" && %w[-c --config].include?(arg) && args[index + 1].to_s.start_with?("model=")
          return args[index + 1].delete_prefix("model=").delete(%("'))
        end
      end
      nil
    end

    # --- daemon and herdr -------------------------------------------------

    def daemon
      @daemon ||= Daemon.new(paths:, env: @env)
    end

    # PANEYARD_REMOTE_URL's Paneyard, or nil when this machine runs its own.
    def remote
      return @remote if defined?(@remote)

      settings, = EnvFile.load(paths.env_file)
      @remote = Remote.from(settings)
    end

    def base_url
      remote ? remote.url : running!.url
    end

    # Starts the daemon if need be, and returns a client for it.
    def connect!
      return connect_remote! if remote

      say dim("Starting Paneyard…") unless daemon.status
      result = daemon.ensure_running
      announce(result)
      @url = result.url
      Client.new(result.url)
    end

    def connect_remote!(quiet: true)
      raise Error, "Paneyard on #{remote.host} is not answering at #{remote.url}." unless remote.up?

      @url = remote.url
      client = Client.new(remote.url, paths: remote)
      ensure_runner!(client, quiet:) if remote.runner?
      client
    end

    def runner_daemon
      @runner_daemon ||= Daemon.new(paths: paths.runner, env: @env, role: "runner")
    end

    # This machine's runner (remote mode with PANEYARD_RUNNER_URL): started
    # if need be, and registered with the orchestrator whenever it started or
    # what it registers changed. A failure here is reported and does not stop
    # the action, which talks to the orchestrator, not the runner.
    def ensure_runner!(client, quiet: true)
      say dim("Starting this machine's runner…") unless quiet || runner_daemon.status
      result = runner_daemon.ensure_running
      register_runner!(client, force: result.started?)
      result
    rescue Error, Client::Error, SystemCallError => error
      raise unless quiet

      warn "paneyard: this machine's runner: #{error.message}"
      nil
    end

    # register_runner, idempotent on the orchestrator's side; skipped when the
    # same registration already went through for this runner process.
    def register_runner!(client, force: false)
      registration = {
        name: remote.runner_name, url: remote.runner_url, orchestrator_url: remote.url,
        projects_dir: File.expand_path(projects_dir_setting || DEFAULT_PROJECTS_DIR),
        checkouts: remote.checkouts(client.workspaces)
      }
      stamp = Digest::SHA256.hexdigest(JSON.generate([ registration, runner_daemon.status&.pid ]))
      file = paths.runner.registration_file
      return if !force && File.exist?(file) && File.read(file).strip == stamp

      result = client.register_runner(**registration)
      Array(result["problems"]).each { |problem| warn "paneyard: runner checkout #{problem['workspace']}: #{problem['message']}" }
      File.write(file, stamp)
      result
    end

    def running!
      daemon.ensure_running.tap { |result| announce(result) }
    end

    def report(result)
      verb = { running: "is running", started: "started", restarted: "restarted", elsewhere: "is running" }.fetch(result.outcome)
      puts "Paneyard #{verb} (pid #{result.pid}) at #{result.url}. State: #{paths.state_dir}"
    end

    # Tell the operator about what they would otherwise only find in a log.
    def announce(result)
      if result.outcome == :elsewhere
        warn "paneyard: running for another herdr server (#{result.herdr_socket}); its sessions open there. " \
          "The restart action moves it to this one."
      end
      return unless result.port_changed?

      notify("Paneyard moved to port #{result.port}",
        "Port #{result.previous_port} was taken. Re-register MCP: #{result.url}/mcp/admin (action: paneyard.setup)")
    end

    # A herdr workspace of Paneyard's: focused here. One in the remote
    # machine's herdr can't be: a plugin can't switch this window to another
    # machine, and the ids mean nothing to this herdr. So the popup closes,
    # leaving a notification that says where to find it.
    def go_to(herdr_workspace, what)
      return herdr("workspace", "focus", herdr_workspace) unless remote

      notify("#{what} is open on #{remote.host}",
        "Select that machine in herdr's sidebar, then its workspace #{herdr_workspace}. " \
        "Paneyard actions run from there go straight to it.")
    end

    def notify(title, body)
      herdr("notification", "show", title, "--body", body)
    end

    def herdr(*args)
      system(herdr_bin, *args, out: File::NULL, err: File::NULL)
    rescue SystemCallError
      false
    end

    # A read-only herdr CLI call's JSON, or nil.
    def herdr_json(*args)
      output, status = Open3.capture2(herdr_bin, *args, err: File::NULL)
      status.success? ? JSON.parse(output) : nil
    rescue SystemCallError, JSON::ParserError
      nil
    end

    def herdr_bin = @env["HERDR_BIN_PATH"].to_s.empty? ? "herdr" : @env["HERDR_BIN_PATH"]

    def context
      @context ||= JSON.parse(@env["HERDR_PLUGIN_CONTEXT_JSON"].to_s.empty? ? "{}" : @env["HERDR_PLUGIN_CONTEXT_JSON"])
    rescue JSON::ParserError
      @context = {}
    end

    def context_dir
      [ context["focused_pane_cwd"], context["workspace_cwd"] ].find { |dir| dir.is_a?(String) && !dir.empty? }
    end

    def herdr_workspace_id
      context["workspace_id"] || @env["HERDR_WORKSPACE_ID"]
    end

    def executable?(name)
      @env["PATH"].to_s.split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, name)) }
    end

    # --- terminal -------------------------------------------------------------

    # A popup closes the moment its command exits, so an error has to wait
    # for a key or nobody sees it.
    def interactive
      yield
      0
    rescue Interrupt
      0
    rescue Error, Client::Error, SystemCallError => error
      say ""
      say "Paneyard: #{error.message}"
      pause
      1
    rescue StandardError => error
      say ""
      say "Paneyard hit an unexpected error: #{error.class}: #{error.message}"
      say dim(error.backtrace&.first.to_s)
      pause
      1
    end

    def ask(prompt)
      @out.print(prompt)
      @out.flush
      @in.gets&.strip
    end

    def pause
      ask(dim("Press Enter to close."))
      nil
    end

    SPINNER = %w[⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏].freeze

    # Says what it is waiting for and returns the block's value. On a
    # terminal the line spins and counts seconds, so a call that takes a
    # while (opening a lobby waits for its CLI to come up) doesn't look stuck.
    def waiting(message)
      unless @out.tty?
        say message
        return yield
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      spinner = Thread.new do
        SPINNER.cycle do |frame|
          elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to_i
          @out.print("\r\e[K#{accent(frame)} #{message} #{dim("#{elapsed}s")}")
          @out.flush
          sleep 0.1
        end
      end
      yield
    ensure
      if spinner
        spinner.kill.join
        @out.print("\r\e[K")
        say message
      end
    end

    def heading(text)
      say ""
      say bold(text)
    end

    def clear_screen
      @out.print("\e[2J\e[H") if @out.tty?
    end

    def rule
      width = [ (IO.console&.winsize&.last || 72) - 1, 72 ].min
      dim("─" * [ width, 24 ].max)
    end

    def say(text)
      @out.puts(text)
    end
    alias_method :puts, :say

    def bold(text) = style(text, 1)
    def dim(text) = style(text, 2)
    def accent(text) = style(text, 36)

    def style(text, code)
      @out.tty? ? "\e[#{code}m#{text}\e[0m" : text
    end
  end
end

if $PROGRAM_NAME == __FILE__
  # What the operator types (a task, a message to a session) is UTF-8
  # whatever locale herdr or the shell started this with: with none, Ruby
  # reads it as US-ASCII and JSON.generate refuses its first non-ASCII
  # character.
  Encoding.default_external = Encoding::UTF_8
  Encoding.default_internal = Encoding::UTF_8
  [ $stdin, $stdout, $stderr ].each { |io| io.set_encoding(Encoding::UTF_8) }
  ARGV.map! { |arg| arg.dup.force_encoding(Encoding::UTF_8) }
  exit PaneyardPlugin::Cli.start(ARGV)
end
