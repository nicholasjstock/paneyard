module Orchestrator
  module Runner
    # Whether this machine has a herdr to run sessions in: its server answers
    # on the socket Runner::Herdr would use. Reported in the runner's `ping`
    # ("herdr"), so that the orchestrator defaults a run that names no backend
    # to the process backend on a machine without herdr
    # (Orchestrator::SessionBackend), instead of queuing a run that can only
    # fail to launch.
    module HerdrPresence
      module_function

      PING_TIMEOUT_SECONDS = 2

      # { "available" => true|false, "reason" => why, for get_settings }.
      def status
        Herdr.request!("ping", timeout: PING_TIMEOUT_SECONDS)
        { "available" => true, "reason" => "herdr answers at #{Herdr.socket_path}" }
      rescue Herdr::Error, SystemCallError => error
        reason = if installed?
          "herdr is installed but not answering at #{Herdr.socket_path} (#{error.message})"
        else
          "herdr is not installed (no #{HerdrSessions.herdr_bin} on PATH) and nothing answers at #{Herdr.socket_path}"
        end
        { "available" => false, "reason" => reason }
      end

      def installed?(bin = HerdrSessions.herdr_bin, path: ENV["PATH"])
        return File.executable?(bin) if bin.include?(File::SEPARATOR)

        path.to_s.split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, bin)) }
      end
    end
  end
end
