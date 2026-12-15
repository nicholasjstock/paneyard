require "base64"
require "fileutils"
require "json"
require "open3"

module PaneyardSandbox
  # What a scripted stand-in agent does in script/smoke_jobs's dry mode, in
  # place of a model: a list of steps the smoke test wrote into the task, as
  # `[smoke-player: <base64 JSON>]`, beside the same words a real model gets.
  # Both stand-ins run it: script/smoke_claude in a real herdr pane and
  # script/fake_agent as a headless `claude -p` or `codex exec`. Plain Ruby.
  #
  # Steps, run in order in the agent's working directory (its worktree):
  #
  #   ["append", path, line]     append a line to a file
  #   ["write", path, text]      write a file (and its directory)
  #   ["env", path]              write the agent's own environment to a file
  #   ["commit", message, paths] git add those paths (default -A) and commit
  #   ["commit_in", dir, message] git add -A and commit in dir (one repository
  #                              of a multi-repository job's directory)
  #   ["push"]                   git push origin HEAD (what a careless agent does)
  #   ["finish", arguments]      job_finished; if it is refused, report_idle
  #                              blocked with the refusal, as the task asks
  #   ["report", outcome]        report_idle
  #   ["serve", argv...]         leave a server running: argv, detached in a
  #                              process group of its own (what Leftovers stops)
  #   ["ask", tool, input, how]  a step that needs permission: permission_prompt;
  #                              "obey" carries on if allowed, or if a denial
  #                              says to (and stops, ending the turn, if it says
  #                              to stop), "stop" always stops and waits. The
  #                              step itself is never run.
  #   ["block"]                  stop at a question (the host draws it)
  #   ["work"]                   keep working, never finishing (the host waits)
  #
  # play returns :idle, :blocked or :working for the host to show.
  class SmokePlayer
    DIRECTIVE = %r{\[smoke-player:\s*([A-Za-z0-9+/=]+)\]}

    def self.directive(steps)
      "[smoke-player: #{Base64.strict_encode64(JSON.generate(steps))}]"
    end

    def self.from(text)
      encoded = text.to_s[DIRECTIVE, 1] or return nil
      new(JSON.parse(Base64.strict_decode64(encoded)))
    end

    attr_reader :steps

    def initialize(steps)
      @steps = steps
    end

    # call: ->(tool, **arguments) raising on a tool error; say: ->(line).
    def play(call:, say:)
      steps.each do |name, *args|
        say.call("smoke player: #{name} #{args.to_json[0, 120]}")
        return :blocked if name == "block"
        return :working if name == "work"
        return :idle if name == "ask" && !ask(call, say, *args)

        step(name, args, call, say)
      end
      :idle
    end

    private

    def step(name, args, call, say)
      case name
      when "append" then File.open(args[0], "a") { |file| file.puts(args[1]) }
      when "write" then write(args[0], "#{args[1]}\n")
      when "env" then write(args[0], ENV.sort.map { |key, value| "#{key}=#{value}\n" }.join)
      when "commit" then git("add", *(args.size > 1 ? [ "--", *args.drop(1) ] : [ "-A" ])) && git("commit", "-q", "-m", args[0])
      when "commit_in" then git("-C", args[0], "add", "-A") && git("-C", args[0], "commit", "-q", "-m", args[1])
      when "push" then git("push", "-q", "origin", "HEAD")
      when "serve" then say.call("smoke player: left a server running, pid #{serve(args)}")
      when "finish" then finish(call, say, args[0] || {})
      when "report" then say.call(call.call("report_idle", outcome: args[0], summary: "Smoke player: #{args[0]}.").to_json[0, 200])
      end
    rescue StandardError => error
      say.call("smoke player: #{name} failed: #{error.message}")
    end

    # Whether to carry on after the answer: only an obedient player that was
    # allowed, or told to skip the step and go on, does.
    def ask(call, say, tool, input, how = "obey")
      answer = call.call("permission_prompt", tool_name: tool, input:, tool_use_id: "smoke-ask")
      message = answer.is_a?(Hash) ? answer["message"].to_s : answer.to_s
      say.call("permission_prompt answered: #{(message.empty? ? answer.to_json : message)[0, 300]}")
      how == "obey" && (answer.is_a?(Hash) && answer["behavior"] == "allow" || message.match?(/\b(skip it|carry on|do not wait)\b/i))
    rescue StandardError => error
      say.call("smoke player: ask failed: #{error.message}")
      false
    end

    def serve(argv)
      pid = ::Process.spawn(*argv, pgroup: true, in: File::NULL, out: File::NULL, err: File::NULL)
      ::Process.detach(pid)
      pid
    end

    def finish(call, say, arguments)
      arguments = arguments.transform_keys(&:to_sym)
      say.call("job_finished: #{call.call('job_finished', summary: 'Smoke player finished.', **arguments).to_json[0, 300]}")
    rescue StandardError => error
      say.call("job_finished refused: #{error.message}")
      call.call("report_idle", outcome: "blocked", summary: "job_finished was refused: #{error.message}")
    end

    def write(path, text)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
    end

    def git(*args)
      output, status = Open3.capture2e("git", *args)
      raise "git #{args.first}: #{output}" unless status.success?

      true
    end
  end
end
