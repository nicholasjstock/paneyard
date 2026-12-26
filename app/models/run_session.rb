require "digest"

# The single execution record for one run: which herdr pane it is running in,
# which OS process, which CLI session, and how it ended. It replaces the old
# Worker registry -- a run no longer decomposes into a queue of per-step
# workers, it is one continuous interactive session that owns the job from
# start to finish.
#
# NOTE ON NAMING: `run_id` here is the integer foreign key to `runs.id`
# (standard Rails `t.references :run`), NOT the `runs.run_id` string natural
# key that the rest of this schema joins on. Reach the string through the
# association: `session.run.run_id`.
#
# herdr -- not Rails -- owns the pty and process lifecycle. This row only
# remembers where things are so Rails can reconcile, prompt, and clean up.
# See Orchestrator::RunSessionRunner.
class RunSession < ApplicationRecord
  # `status` describes what the session is doing; `ended_at` decides whether
  # it is still holding a concurrency slot. Keeping those separate matters:
  # "blocked" is a live state (the agent is waiting at a question in its own
  # pane, process still up, operator able to answer right there), while
  # outcome "blocked" is a terminal one (it gave up and handed the run back).
  # The partial unique index on run_sessions keys off ended_at for the same
  # reason, so anything that ends a session must set it.
  STATUSES = %w[starting running blocked done failed closed].freeze
  OUTCOMES = %w[done blocked failed].freeze
  # Drivers Paneyard launches with `--permission-mode bypassPermissions`
  # (claude, either backend; codex has its own full-access flag and never
  # asks).
  BYPASS_PERMISSIONS_DRIVERS = %w[claude].freeze

  belongs_to :run
  # This session's own checkpoints, oldest first -- see RunSessionRunner's use
  # of the last one to learn whether a session already reported success
  # before its pane or process disappeared.
  has_many :checkpoints, -> { order(:created_at, :id) }, class_name: "RunCheckpoint", inverse_of: :run_session

  validates :driver, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :outcome, inclusion: { in: OUTCOMES }, allow_nil: true

  scope :live, -> { where(ended_at: nil) }


  def self.issue_capability
    token = SecureRandom.hex(32)
    [ token, Digest::SHA256.hexdigest(token) ]
  end

  def self.authenticate_capability(token)
    return if token.blank?

    live.find_by(capability_token_digest: Digest::SHA256.hexdigest(token))
  end

  # From what Paneyard launched it with, never from anything the agent says.
  def bypass_permissions?
    BYPASS_PERMISSIONS_DRIVERS.include?(driver)
  end

  # A permission question answered "allow" (McpTools::PermissionPromptTool):
  # kept for the operator, changing nothing about the session or its run.
  def record_allowed_permission!(tool_name:, input:)
    with_lock do
      update!(allowed_permissions: allowed_permissions + [ { "at" => Time.current.iso8601, "tool_name" => tool_name, "input" => input } ])
    end
    Rails.logger.info("[PermissionPrompt] run #{run.run_id}: allowed #{tool_name} #{input.squish.truncate(500)}")
  end

  # A permission question answered "deny" (McpTools::PermissionPromptTool): a
  # note for the operator, not a report. It changes nothing about the session
  # or its run; the session is reported blocked only if it then stops without
  # finishing (RunSessionRunner.report_denied_stop!).
  def record_denied_permission!(tool_name:, input:)
    with_lock do
      update!(denied_permissions: denied_permissions + [ { "at" => Time.current.iso8601(6), "tool_name" => tool_name, "input" => input } ])
    end
    Rails.logger.info("[PermissionPrompt] run #{run.run_id}: denied #{tool_name} #{input.squish.truncate(500)}")
  end

  def live?
    ended_at.nil?
  end

  def ended?
    !live?
  end

  # True once herdr no longer knows the pane, which is the one signal that
  # cannot be recovered from -- the operator closed it by hand, or the whole
  # herdr server restarted.
  # Lives in its own named herdr session (a headless run), which
  # `herdr session attach <name>` opens.
  def headless?
    herdr_session.present?
  end

  # A headless session in a named herdr session other runs share: ending it
  # closes only its own herdr workspace, never the shared session.
  def shared_herdr_session?
    Orchestrator::JobConfig.shared_herdr_session_name?(herdr_session)
  end

  # The operator took this process-backend session over in their own
  # terminal (`paneyard takeover`): its process was stopped on purpose, and the
  # session stays open until they close it.
  def taken_over?
    taken_over_at.present?
  end

  def pane_gone?
    herdr_pane_id.blank?
  end
end
