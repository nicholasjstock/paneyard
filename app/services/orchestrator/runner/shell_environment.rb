require "open3"
require "timeout"

module Orchestrator
  module Runner
    # What the operator's own shell adds to the environment, as a terminal (or
    # a herdr pane) would have it: asked once of their login shell, run as an
    # interactive one so that it reads the files where people put
    # ~/.local/bin on PATH and say where their CLIs keep their settings
    # (CLAUDE_CONFIG_DIR, CODEX_HOME). The process backend starts its CLI
    # directly, with no shell around it, so without this it has only what the
    # daemon was started with: no agent CLI on PATH, or one that looks for its
    # sign-in in the wrong directory.
    #
    # Only reads: it runs the shell to print its environment.
    module ShellEnvironment
      MARK = "__paneyard_environment__"
      WAIT_SECONDS = 10
      # The shell's own, about that one shell and not the operator's setup.
      ITS_OWN = %w[_ PWD OLDPWD SHLVL TERM].freeze

      module_function

      # `env` with the variables the shell has and it lacks, and the shell's
      # PATH entries before its own. Nothing `env` already has is replaced,
      # and it is unchanged when the shell cannot be asked.
      def for(env)
        shell = env["SHELL"].to_s
        asked = (@asked ||= {})
        asked[shell] = ask(env) unless asked.key?(shell)
        theirs = asked[shell]
        theirs.except("PATH").merge(env).merge("PATH" => merge(theirs["PATH"], env["PATH"])).compact
      end

      def ask(env, wait: WAIT_SECONDS)
        shell = env["SHELL"].to_s
        return {} if shell.empty? || !File.executable?(shell)

        output = +""
        Open3.popen2e(env.merge("TERM" => "dumb"), shell, "-lic", "printf '\\n#{MARK}'; env -0; printf '#{MARK}\\n'",
          unsetenv_others: true, pgroup: true) do |input, out, thread|
          input.close
          out.binmode
          begin
            Timeout.timeout(wait) { output = out.read.to_s }
          rescue Timeout::Error
            ::Process.kill("KILL", -thread.pid) rescue nil
          end
        end
        printed = output.b[/#{MARK}(.*)#{MARK}/mn, 1].to_s
        printed.split("\0").filter_map { |pair| pair.force_encoding(Encoding::UTF_8).split("=", 2) if pair.include?("=") && pair.valid_encoding? }
          .to_h.except(*ITS_OWN)
      rescue SystemCallError, IOError
        {}
      end

      def merge(first, second)
        [ *first.to_s.split(File::PATH_SEPARATOR), *second.to_s.split(File::PATH_SEPARATOR) ].reject(&:empty?).uniq.join(File::PATH_SEPARATOR).presence
      end

      def forget! = @asked = {}
    end
  end
end
