module Orchestrator
  # Which backend runs a run's session (docs/process-backend.md):
  #
  #   herdr    (default where herdr is present) an interactive CLI in a herdr pane: the operator's
  #            herdr, or a named herdr session for a headless run
  #   process  a headless CLI (`claude -p`, `codex exec`) as a detached
  #            process on the runner, with its stream-json output in files;
  #            no herdr at all
  #
  # A run's backend is fixed when it is queued: queue_run's `backend`, else
  # its workspace's default (workspaces.default_backend), else the instance
  # default (Setting default_backend), else the machine's: herdr where the
  # run's runner reports a herdr that answers (`ping(herdr: true)`), and
  # process where it does not -- a machine with no herdr installed or
  # running, where a herdr run could only fail to launch. A runner that does
  # not answer, or does not say (older code refuses the argument), keeps herdr. Only "process" is stored
  # (runs.job_config "backend"), so a herdr run's configuration is what it
  # always was. The rest of the orchestrator does not branch on it: it is
  # handed to the runner (provision_worktree's `backend`, the session spec),
  # which answers the same calls either way (Runner::Local).
  module SessionBackend
    class Invalid < ArgumentError; end

    module_function

    BACKENDS = %w[herdr process].freeze
    DEFAULT = "herdr".freeze

    def resolve(explicit, workspace:, runner: nil)
      name = explicit.to_s.strip.presence || workspace&.default_backend.presence || Setting["default_backend"] ||
        machine_default(runner).fetch(:backend)
      validate!(name)
    end

    # The default for a job that names none and whose workspace has none
    # (get_settings): { backend:, source: "setting" | "machine", reason: }.
    def instance_default(runner = nil)
      setting = Setting["default_backend"]
      return { backend: setting, source: "setting", reason: "the instance setting default_backend" } if setting

      machine_default(runner).merge(source: "machine")
    end

    # herdr where the runner's herdr answers, else process.
    def machine_default(runner = nil)
      herdr = herdr_presence(runner)
      return { backend: "process", reason: herdr["reason"].presence || "herdr is not available" } if herdr["available"] == false

      { backend: DEFAULT, reason: herdr["reason"].presence || "the runner does not say whether herdr is available" }
    end

    # What the runner (a RegisteredRunner, nil for the local one) says about
    # its herdr; {} when it cannot be asked.
    def herdr_presence(runner)
      presence = Runner.for(runner).ping(herdr: true)["herdr"]
      presence.is_a?(Hash) ? presence : {}
    rescue Runner::Error
      {}
    end

    def validate!(name)
      raise Invalid, "backend must be one of #{BACKENDS.join(', ')}" unless BACKENDS.include?(name)

      name
    end
  end
end
