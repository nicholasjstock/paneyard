module Orchestrator
  # Which backend runs a run's session (docs/process-backend.md):
  #
  #   herdr    (default) an interactive CLI in a herdr pane: the operator's
  #            herdr, or a named herdr session for a headless run
  #   process  a headless CLI (`claude -p`, `codex exec`) as a detached
  #            process on the runner, with its stream-json output in files;
  #            no herdr at all
  #
  # A run's backend is fixed when it is queued: queue_run's `backend`, else
  # its workspace's default (workspaces.default_backend), else the instance
  # default (Setting default_backend), else herdr. Only "process" is stored
  # (runs.job_config "backend"), so a herdr run's configuration is what it
  # always was. The rest of the orchestrator does not branch on it: it is
  # handed to the runner (provision_worktree's `backend`, the session spec),
  # which answers the same calls either way (Runner::Local).
  module SessionBackend
    class Invalid < ArgumentError; end

    module_function

    BACKENDS = %w[herdr process].freeze
    DEFAULT = "herdr".freeze

    def resolve(explicit, workspace:)
      name = explicit.to_s.strip.presence || workspace&.default_backend.presence || Setting["default_backend"] || DEFAULT
      validate!(name)
    end

    def validate!(name)
      raise Invalid, "backend must be one of #{BACKENDS.join(', ')}" unless BACKENDS.include?(name)

      name
    end
  end
end
