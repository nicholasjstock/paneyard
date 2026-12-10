require "open3"
require "timeout"

module Orchestrator
  module Runner
    # The PATH the operator's own shell has, as a terminal (or a herdr pane)
    # would give it: asked once of their login shell, run as an interactive
    # one so that it reads the files where people put ~/.local/bin and the
    # like. The process backend starts its CLI directly, with no shell around
    # it, so without this it has only the daemon's PATH, which need not hold
    # the agent CLI or the tools its commands use.
    #
    # Only reads: it runs the shell to print one variable.
    module ShellPath
      MARK = "__paneyard_path__"
      WAIT_SECONDS = 10

      module_function

      # `env`'s PATH with the shell's entries first; unchanged when the shell
      # cannot be asked.
      def for(env)
        shell = env["SHELL"].to_s
        asked = (@asked ||= {})
        asked[shell] = ask(env) unless asked.key?(shell)
        merge(asked[shell], env["PATH"])
      end

      def ask(env, wait: WAIT_SECONDS)
        shell = env["SHELL"].to_s
        return "" if shell.empty? || !File.executable?(shell)

        output = +""
        Open3.popen2e(env.merge("TERM" => "dumb"), shell, "-lic", %(printf '\\n#{MARK}%s#{MARK}\\n' "$PATH"),
          unsetenv_others: true, pgroup: true) do |input, out, thread|
          input.close
          begin
            Timeout.timeout(wait) { output = out.read.to_s }
          rescue Timeout::Error
            ::Process.kill("KILL", -thread.pid) rescue nil
          end
        end
        output.scrub[/#{MARK}(.*?)#{MARK}/m, 1].to_s
      rescue SystemCallError, IOError
        ""
      end

      def merge(first, second)
        [ *first.to_s.split(File::PATH_SEPARATOR), *second.to_s.split(File::PATH_SEPARATOR) ].reject(&:empty?).uniq.join(File::PATH_SEPARATOR)
      end

      def forget! = @asked = {}
    end
  end
end
