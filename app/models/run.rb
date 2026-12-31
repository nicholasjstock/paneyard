# One queued job: a task, the worktree it runs in, and what became of it.
#
# A run does not decompose into steps. It is claimed by RunDispatchJob when a
# concurrency slot frees, handed to one interactive session that owns it from
# start to finish (RunSession), and ends when that session reports back.
class Run < ApplicationRecord
  # Removed in 20260709175910_remove_scenario_and_frontend_url_from_runs,
  # 20260817120200_simplify_runs and 20260926170000_remove_pull_request_publication.
  # Kept ignored so a long-lived Rails process
  # with stale schema metadata does not try to write them.
  self.ignored_columns += %w[
    scenario frontend_url active_branch_key phase phase_owner phase_summary phase_updated_at
    supervisor_pid capacity_available_at interactive_mode log_path parent_run_id
    github_issue_url github_issue_status conversation_pr_status
    publication_status publication_started_at publication_completed_at publication_error
    pull_request_url last_pull_request_comment_id
  ]

  LAUNCHER_VARIANTS = %w[claude codex opencode].freeze
  # A command session's launcher_variant (queue_run's kind command,
  # Orchestrator::CommandSession): a command, no agent.
  COMMAND = "command".freeze
  # How its session runs (Orchestrator::JobConfig): in the operator's herdr
  # like any run, or headless, in a dedicated named herdr session of its own
  # that nobody sees until they attach to it.
  EXECUTION_MODES = %w[interactive headless].freeze
  # What ends it: the operator, after review (the default), or the session
  # itself through job_finished, handing off a local candidate without any
  # push or merge (local_handoff, which the caller authorizes when queuing).
  FINISH_POLICIES = %w[operator_review local_handoff].freeze
  # queued          -- created, waiting for a concurrency slot
  # launching       -- claimed by the dispatcher; worktree/session coming up
  # running         -- a live session owns it
  # awaiting_review -- session reported idle; the operator decides what next
  STATUSES = %w[queued launching running awaiting_review stopped completed failed].freeze
  NON_TERMINAL_STATUSES = %w[queued launching running awaiting_review].freeze
  # Something is, or is about to be, working in the run's worktree.
  SESSION_ACTIVE_STATUSES = %w[queued launching running].freeze

  belongs_to :workspace
  # The machine the run happens on (Orchestrator::Runner.for(run)). Local
  # unless the caller named another.
  belongs_to :runner, class_name: "RegisteredRunner", inverse_of: :runs

  # Ordinary integer FK, unlike the string-run_id associations below: a
  # RunSession is Rails' own bookkeeping and never crosses the MCP wire, so it
  # has no reason to join on the natural key.
  has_many :run_sessions, dependent: :destroy
  # The run's own history: one row per time a session reported going idle.
  has_many :checkpoints, -> { chronological }, class_name: "RunCheckpoint", inverse_of: :run, dependent: :destroy
  # Each time it moved between runners (Orchestrator::RunMove), oldest first.
  has_many :moves, -> { chronological }, class_name: "RunMoveRecord", inverse_of: :run, dependent: :destroy


  validates :run_id, presence: true, uniqueness: true
  validates :task, presence: true
  validates :target_root, presence: true
  # The branch the run's worktree starts from and its work merges back into.
  # Fixed when the run is queued (the workspace's default unless the caller
  # named one), so changing the workspace's default later does not move it.
  validates :base_branch, presence: true, format: { with: Orchestrator::GitRef::BRANCH_FORMAT, message: "is not a valid branch name" }
  # On create only: runs from before opencode was dropped still settle.
  validates :launcher_variant, inclusion: { in: [ *LAUNCHER_VARIANTS, COMMAND ] }, on: :create
  # Blank means the driver's default (Orchestrator::DefaultModels). A model id
  # becomes one argv element of the session's command line, so it may never
  # look like a flag.
  validates :model, format: { with: %r{\A[A-Za-z0-9][\w.:/\[\]@-]*\z} }, allow_blank: true
  validates :status, inclusion: { in: STATUSES }
  validates :execution_mode, inclusion: { in: EXECUTION_MODES }
  validates :finish_policy, inclusion: { in: FINISH_POLICIES }
  validates :expected_base_sha, format: { with: /\A\h{7,64}\z/ }, allow_blank: true
  validate :job_config_is_a_hash
  validate :launch_artifacts_are_safe
  # queue_run's `after` (Orchestrator::RunDependencies): run_ids whose work
  # must be merged into this run's base branch before it first launches.
  validate :dependency_run_ids_are_a_list
  validate :repositories_are_a_list

  before_validation :default_base_branch, on: :create
  before_validation :default_runner, on: :create

  scope :active, -> { where(status: NON_TERMINAL_STATUSES) }
  scope :queued, -> { where(status: "queued") }


  # Every bus-only entrypoint (a session's own MCP calls) can reference a
  # runId that was never launched through the UI. Placeholder values keep the
  # row valid without pretending to know real task/target_root data.
  def self.find_or_create_for_bus!(run_id)
    find_by(run_id: run_id) || create_for_bus!(run_id)
  end

  def self.create_for_bus!(run_id)
    default_workspace = Workspace.default
    unless default_workspace
      run = new
      run.errors.add(:workspace, "must exist before creating runs")
      raise ActiveRecord::RecordInvalid.new(run)
    end

    create!(
      run_id: run_id,
      task: "(unspecified — auto-created from bus activity)",
      workspace: default_workspace,
      target_root: default_workspace.checkouts.first&.repository_path || "(unknown)",
      launcher_variant: "codex",
      status: "running"
    )
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
    find_by!(run_id: run_id)
  end

  def active?
    NON_TERMINAL_STATUSES.include?(status)
  end

  def terminal?
    !active?
  end

  # The one session currently holding this run's concurrency slot, if any. A
  # run never has two live sessions at once -- see the partial unique
  # index on run_sessions.
  def live_session
    run_sessions.live.order(created_at: :desc).first
  end

  def latest_session
    run_sessions.order(created_at: :desc).first
  end

  def headless?
    execution_mode == "headless"
  end

  # A command session: a command in a checkout at a commit, with no agent,
  # no branch and nothing merged back (Orchestrator::CommandSession).
  def command?
    launcher_variant == COMMAND
  end

  # A server-like command (port or longLived): up until cancelled or its
  # timeout, and holding no command slot.
  def long_lived_command?
    command? && job_config["long_lived"] == true
  end

  def local_handoff?
    finish_policy == "local_handoff"
  end

  # The caller's own instructions for the agent's prompt (RunPrompt), if any.
  def instructions
    job_config["instructions"].presence
  end

  # Worktree paths or globs local_handoff saves beside the run's runtime
  # files before the worktree can go.
  def artifact_patterns
    Array(job_config["artifacts"])
  end

  # How many more successors a local handoff may queue: each one gets one
  # fewer, so an authorized chain always ends.
  def successor_budget
    job_config["successors"].to_i
  end

  # A headless run's shared named herdr session (queue_run's herdrSession),
  # or nil for a pyd-<run> session of its own.
  def shared_herdr_session
    job_config["herdr_session"].presence
  end

  # Which backend runs its session (Orchestrator::SessionBackend): herdr, or
  # process (docs/process-backend.md), chosen when it was queued.
  def backend
    job_config["backend"].presence || Orchestrator::SessionBackend::DEFAULT
  end

  def process_backend?
    backend == "process"
  end

  # queue_run's sessionTools "report": the session's /mcp/run has only
  # report_idle, job_finished and the permission prompt (JobConfig).
  def report_only_tools?
    job_config["session_tools"] == "report"
  end

  # queue_run's extraMcpServers: the names of the instance's extra MCP servers
  # (Runner::ExtraMcpServers) this job gets, or nil for all of them.
  def extra_mcp_server_names
    job_config["extra_mcp_servers"]
  end

  # Past this long, RunSessionRunner.refresh! ends the session as failed.
  def timeout_minutes
    job_config["timeout_minutes"].presence&.to_i
  end

  def managed_worktree?
    worktree_name.present?
  end

  # Nothing is working in the worktree any more: the run has finished, or is
  # awaiting review with its session closed.
  def session_over?
    !status.in?(SESSION_ACTIVE_STATUSES) && live_session.nil?
  end

  # Still on disk after its session ended. WorktreeJanitor removes every such
  # worktree whose work is in its base branch or pushed, so one that remains
  # holds work that exists nowhere else, and is kept until the operator deals
  # with it.
  #
  # target_root existing as a directory is not enough: it is the workspace's
  # repository until GitWorktree.provision! records the run's own worktree,
  # and a worktree already removed can leave an inert leftover directory
  # behind. The runner asks git whether target_root is actually a linked
  # worktree of the repository, ruling out both.
  def kept_worktree?
    repository = workspace.checkout_path(runner)
    return false unless managed_worktree? && target_root.present? && repository.present? && session_over?

    runner = Orchestrator::Runner.for(self)
    return true if runner.worktree_registered?(repository_path: repository, path: target_root)

    # A multi-repository job's others are its work too.
    extra_worktrees.any? do |worktree|
      worktree["repository_path"].present? && worktree["path"].present? &&
        runner.worktree_registered?(repository_path: worktree["repository_path"], path: worktree["path"])
    end
  end

  # The workspace's repository checkout on this run's runner. Raises when
  # that runner has none yet: a run queued on such a runner gets it cloned at
  # launch (Orchestrator::WorkspaceCheckout.ensure!, from GitWorktree.provision!).
  def repository_path
    workspace.repository_path_for(runner)
  end

  # --- repositories (docs/multi-repository.md) ------------------------------
  #
  # A job queued in a workspace with several repositories has a worktree of
  # each, side by side in one job directory: the primary one's is
  # target_root, <job directory>/<its name>, on branch_name from base_branch
  # as for any run; the others are `repositories`, each { "name",
  # "base_branch", "branch", "base_sha" }, at <job directory>/<name>. A
  # one-repository job has none, and its worktree is where it always was.

  def multi_repository?
    repositories.present?
  end

  # The directory its session starts in: the job directory, or the one
  # worktree.
  def job_root
    multi_repository? && branch_name.present? ? File.dirname(target_root.to_s) : target_root
  end

  def primary_repository_name
    multi_repository? && branch_name.present? ? File.basename(target_root.to_s) : workspace.primary_repository_name
  end

  def repository_names
    [ primary_repository_name, *repositories.map { |repository| repository["name"] } ]
  end

  # Every worktree it has or will have, primary first: { "name", "primary",
  # "repository_path" (its checkout on the run's runner, nil when it has
  # none yet), "path" (nil before launch), "branch", "base_branch",
  # "base_sha" }.
  def worktrees
    primary = {
      "name" => primary_repository_name, "primary" => true, "repository_path" => source_root.presence || workspace.checkout_path(runner),
      "path" => (target_root if managed_worktree? && branch_name.present?), "branch" => branch_name,
      "base_branch" => base_branch, "base_sha" => base_sha
    }
    [ primary ] + repositories.map do |repository|
      name = repository.fetch("name")
      { "name" => name, "primary" => false, "repository_path" => workspace.repository_checkout_path(name, runner),
        "path" => (File.join(job_root, name) if primary["path"]), "branch" => repository["branch"],
        "base_branch" => repository.fetch("base_branch"), "base_sha" => repository["base_sha"] }
    end
  end

  # The other repositories' worktrees.
  def extra_worktrees
    worktrees.drop(1)
  end

  def to_param
    run_id
  end

  private

  def default_base_branch
    self.base_branch = workspace&.default_base_branch if base_branch.blank?
  end

  def default_runner
    self.runner ||= RegisteredRunner.local
  end

  def job_config_is_a_hash
    errors.add(:job_config, "must be an object") unless job_config.is_a?(Hash)
  end

  def dependency_run_ids_are_a_list
    unless dependency_run_ids.is_a?(Array) && dependency_run_ids.all? { |id| id.is_a?(String) && id.present? }
      errors.add(:dependency_run_ids, "must be a list of run ids")
    end
  end

  def repositories_are_a_list
    valid = repositories.is_a?(Array) && repositories.all? do |repository|
      repository.is_a?(Hash) && repository["name"].to_s.match?(Workspace::REPOSITORY_NAME) &&
        repository["base_branch"].to_s.match?(Orchestrator::GitRef::BRANCH_FORMAT)
    end
    errors.add(:repositories, "must be a list of { name, base_branch }") unless valid
  end

  def launch_artifacts_are_safe
    Array(launch_artifacts).each do |artifact|
      name = artifact["name"] || artifact[:name]
      if name.blank? || name.include?("/") || name.include?("\\") || [ ".", ".." ].include?(name)
        errors.add(:launch_artifacts, "contains an unsafe artifact name")
      end
    end
  end
end
