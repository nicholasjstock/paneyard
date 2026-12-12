# A registered repository the orchestrator runs jobs against: a name, the
# repository's origin, and the branch runs start from unless they name
# another (Run#base_branch).
#
# Where it is checked out is per runner (WorkspaceCheckout): each runner,
# the local one included, has an optional checkout of it, at whatever path
# that machine keeps it. A runner without one gets one when it first needs
# it, cloned from origin_url into its projects directory
# (Orchestrator::WorkspaceCheckout). Runs never work in a checkout: herdr
# creates each run's worktree of it, where its own configuration puts
# worktrees (Orchestrator::GitWorktree). A checkout is the operator's, and
# the local one their lobby's (Lobby): Paneyard never deletes or resets it,
# and switches its branch only when the operator opens the lobby on another
# branch, and only when nothing can be lost (Orchestrator::LobbyOpen).
#
# It may hold several repositories (docs/multi-repository.md): an ordered
# list whose first, primary, one is everything above -- its origin, its
# default base branch, its checkouts -- named repository_name (else from
# its checkout's directory), and whose others are extra_repositories, each
# with a name, a default base branch, an origin and a checkout per runner.
# With none (every workspace from before) it is one repository, and
# everything works exactly as it always did. A job in a workspace with more
# gets a worktree of each (Orchestrator::GitWorktree, Run#worktrees).
class Workspace < ApplicationRecord
  # A repository's name: one directory of a job's (job/<name>/), unique in
  # the workspace.
  REPOSITORY_NAME = /\A(?!\.\.?\z)[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/

  # Removed in 20261127100000_make_workspaces_a_name_and_an_origin: the local
  # checkout is a workspace_checkouts row like any other runner's. Ignored so
  # a long-lived process with stale schema metadata does not write it.
  self.ignored_columns += %w[repository_path]

  has_many :runs, dependent: :restrict_with_error
  has_many :lobbies, dependent: :destroy
  # Where the repository is checked out on each runner's machine.
  has_many :checkouts, class_name: "WorkspaceCheckout", inverse_of: :workspace, dependent: :delete_all, autosave: true

  validates :name, presence: true, uniqueness: true
  validates :default_base_branch, presence: true, format: { with: Orchestrator::GitRef::BRANCH_FORMAT, message: "is not a valid branch name" }
  validate :layout_is_valid
  validate :repositories_are_valid
  # The backend runs queued here get when they name none (nil: the instance
  # default; Orchestrator::SessionBackend).
  validates :default_backend, inclusion: { in: Orchestrator::SessionBackend::BACKENDS }, allow_nil: true

  # A blank layout is stored as NULL, which means the default. A valid one is
  # stored as canonical YAML whatever form it arrived in (the workspace form's
  # layout editor submits JSON); an invalid one is kept as submitted so the
  # form can show it back beside its errors.
  normalizes :layout, with: ->(text) { normalize_layout(text) }
  normalizes :origin_url, with: ->(url) { url.strip.presence }

  def self.normalize_layout(text)
    text = text.gsub("\r\n", "\n").strip.presence
    return if text.nil?

    Orchestrator::WorkspaceLayout.dump(Orchestrator::WorkspaceLayout.parse(text))
  rescue Orchestrator::WorkspaceLayout::Invalid
    text
  end

  def self.default
    order(:created_at).first
  end

  # The lobby Paneyard last knew to be open, live or not: LobbyOpen.status
  # says which.
  def open_lobby
    lobbies.open.order(:created_at).last
  end

  # The repository's checkout on runner's machine (nil: the local runner's),
  # or nil when that runner has none yet. One recorded since the
  # association was loaded (a clone, a runner registering) is found too.
  def checkout_for(runner)
    runner ||= RegisteredRunner.local
    checkouts.target.find { |checkout| checkout.runner_id == runner.id } ||
      (persisted? ? checkouts.find_by(runner_id: runner.id) : nil)
  end

  def checkout_path(runner)
    checkout_for(runner)&.repository_path
  end

  # The checkout's path on runner's machine, a path the orchestrator only
  # hands back to that runner. Raises when that runner has none:
  # Orchestrator::WorkspaceCheckout.ensure! is what makes one.
  def repository_path_for(runner)
    runner ||= RegisteredRunner.local
    checkout_path(runner) ||
      raise(Orchestrator::Runner::Error, "workspace #{name.inspect} has no checkout on runner #{runner.name.inspect}")
  end

  # The local runner's checkout, or nil: what list_workspaces shows as
  # repositoryPath, the path an operator on this machine knows it by.
  def repository_path
    checkout_path(RegisteredRunner.local)
  end

  # Records (or moves) the local runner's checkout. The same as recording any
  # runner's (record_checkout), for the common case.
  def repository_path=(path)
    record_checkout(RegisteredRunner.local, path)
  end

  # Records (or moves) runner's checkout at path, saved with the workspace.
  def record_checkout(runner, path)
    checkout = checkout_for(runner) || checkouts.build(runner:)
    checkout.repository_path = path
    checkout
  end

  # The runners it is checked out on, local first, then by name.
  def checked_out_runners
    checkouts.map(&:runner).sort_by { |runner| [ runner.local? ? 0 : 1, runner.name ] }
  end

  # --- repositories ---------------------------------------------------------

  # The primary repository's name: the one recorded, else its local
  # checkout's directory (any checkout's, else its origin's, else the
  # workspace's own name), made a valid name.
  def primary_repository_name
    return repository_name if repository_name.present?

    source = repository_path || checkouts.target.first&.repository_path || checkouts.first&.repository_path ||
      origin_url.to_s.sub(%r{/+\z}, "").split(%r{[/:]}).last.to_s.delete_suffix(".git").presence || name
    self.class.repository_name_from(source)
  end

  def self.repository_name_from(path)
    slug = File.basename(path.to_s).gsub(/[^A-Za-z0-9._-]+/, "-").sub(/\A[^A-Za-z0-9]+/, "").first(63)
    slug.match?(REPOSITORY_NAME) ? slug : "repo"
  end

  # More than one repository: its jobs get a job directory.
  def multi_repository?
    extra_repositories.present?
  end

  # Every repository, primary first: [{ "name", "primary", "default_base_branch",
  # "origin_url" }].
  def repository_list
    [ { "name" => primary_repository_name, "primary" => true, "default_base_branch" => default_base_branch, "origin_url" => origin_url } ] +
      extra_repositories.map { |repository| repository.slice("name", "default_base_branch", "origin_url").merge("primary" => false) }
  end

  def repository_names
    repository_list.map { |repository| repository.fetch("name") }
  end

  # An extra repository's entry, by name; nil for the primary or none.
  def extra_repository(name)
    extra_repositories.find { |repository| repository["name"] == name.to_s }
  end

  # The repository's checkout on runner's machine (nil: the local one), or
  # nil when it has none yet. The primary's is checkout_path.
  def repository_checkout_path(name, runner = nil)
    runner ||= RegisteredRunner.local
    return checkout_path(runner) if name.to_s == primary_repository_name

    extra_repository(name)&.dig("checkouts", runner.id.to_s)
  end

  # Adds an extra repository (Orchestrator::WorkspaceRegistration.add_repository
  # checks it first). Fixes the primary's name, so it never changes under a
  # job that uses it.
  def add_extra_repository(name:, default_base_branch:, origin_url:, runner:, path:)
    self.repository_name ||= primary_repository_name
    self.extra_repositories = extra_repositories + [
      { "name" => name, "default_base_branch" => default_base_branch, "origin_url" => origin_url,
        "checkouts" => { runner.id.to_s => path } }
    ]
  end

  # Records runner's checkout of an extra repository.
  def record_extra_checkout(name, runner, path)
    self.extra_repositories = extra_repositories.map do |repository|
      next repository unless repository["name"] == name

      repository.merge("checkouts" => repository.fetch("checkouts", {}).merge(runner.id.to_s => path))
    end
  end

  # The active jobs that use repository `name`: every one of a one-repository
  # job's is the primary's.
  def runs_using_repository(name)
    runs.active.select { |run| run.repository_names.include?(name) }
  end

  private

  def repositories_are_valid
    unless extra_repositories.is_a?(Array) && extra_repositories.all? { |repository| repository.is_a?(Hash) }
      return errors.add(:extra_repositories, "must be a list of repositories")
    end

    names = [ primary_repository_name, *extra_repositories.map { |repository| repository["name"].to_s } ]
    errors.add(:repository_name, "#{repository_name.inspect} is not a repository name") if repository_name.present? && !repository_name.match?(REPOSITORY_NAME)
    extra_repositories.each do |repository|
      name = repository["name"].to_s
      errors.add(:extra_repositories, "#{name.inspect} is not a repository name (letters, digits, . _ -)") unless name.match?(REPOSITORY_NAME)
      branch = repository["default_base_branch"].to_s
      errors.add(:extra_repositories, "#{name}: #{branch.inspect} is not a valid branch name") unless branch.match?(Orchestrator::GitRef::BRANCH_FORMAT)
      Hash(repository["checkouts"]).each_value do |path|
        unless Orchestrator::Sandbox.allows_path?(path)
          errors.add(:extra_repositories, "#{name}: #{path} must be inside the sandbox root #{Orchestrator::Sandbox.root}")
        end
      end
    end
    names.tally.select { |_name, count| count > 1 }.each_key do |name|
      errors.add(:extra_repositories, "has #{name.inspect} more than once; each repository's name is unique in the workspace")
    end
  end

  def layout_is_valid
    return if layout.blank?

    Orchestrator::WorkspaceLayout.errors_for(layout).each { |message| errors.add(:layout, message) }
  end
end
