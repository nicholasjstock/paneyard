module McpTools
  class QueueRunTool < MCP::Tool
    tool_name "queue_run"
    # Shared by /mcp/run and /mcp/admin, so the text must not assume which
    # kind of caller is reading it.
    description "Queue a separate job. It gets its own worktree, `paneyard/<name>` branch and agent session, " \
      "and in a workspace with several repositories (list_workspaces' repositories) one job directory with a " \
      "worktree of every repository at <job directory>/<name>, each on that branch from its own base, so one job " \
      "can change several repositories together (queue one job, not one per repository); it " \
      "starts when a concurrency slot frees, and shares none of your context -- write the task as a complete " \
      "brief: goal, constraints, relevant files, and how to tell it worked. Its branch starts from baseBranch (any " \
      "local branch of the workspace's repository, checked out or not; default: the workspace's defaultBaseBranch) " \
      "and the job merges back into that branch when asked to merge. From outside a run, pass the branch you have " \
      "checked out unless the operator names another. From inside a run, use it only for follow-up " \
      "work the operator asked for, never to hand off your own task. From inside a run, workspace defaults to your " \
      "own. From outside one it is required: call list_workspaces and pass the workspace whose repositoryPath is " \
      "the repository you mean, or, if none is, register it with register_workspace first. When this job must build " \
      "on other jobs' work, pass their runIds as after: it stays queued, holding no slot, until each of them has " \
      "its commits merged into the shared baseBranch, and only then gets its worktree, from the base including " \
      "that work (in a workspace with several repositories: in each repository's own base, for every repository it changed). If one of them fails or is stopped first, it waits as blocked (get_run says why) instead of " \
      "launching. Use after for a genuine order dependency, not to serialise jobs that merely touch the same files. " \
      "Pass runner (a machine, from list_runners where offered) only when the operator names one; by default the job " \
      "runs on your own machine from inside a run, else on a runner with a checkout of the workspace (the local one " \
      "first). A runner without one clones the repository into its projects directory when the job starts. " \
      "Operator-only (/mcp/admin), opt-in: instructions (added to the agent's prompt after Paneyard's own rules), " \
      "finishPolicy local_handoff (the job commits locally and ends itself with job_finished, no push or merge, saving " \
      "artifacts and optionally queuing up to `successors` follow-ups from its candidate commit), mode headless (its " \
      "session runs in a named herdr session of its own, or the shared one herdrSession names, attachable later with " \
      "the command get_run shows) and " \
      "timeoutMinutes. files: long material for the job, more than instructions holds, as an object of " \
      "{ name: text } (names like brief.md or inputs/run-146.md; at most #{Orchestrator::BriefFiles::MAX_FILES} files, " \
      "#{Orchestrator::BriefFiles::MAX_CHARS} characters each, #{Orchestrator::BriefFiles::MAX_TOTAL_CHARS} in all). " \
      "Paneyard writes them into the brief/ folder of the job's scratch folder, outside its worktree " \
      "($PANEYARD_BRIEF_DIR), and tells the job where they are. Without them a job is interactive and waits for operator review, as always. backend: herdr " \
      "(an agent in a herdr pane) or process (a headless CLI process with no herdr, its transcript and cost in get_run); " \
      "default the workspace's, else the instance's, else herdr. clientKey: your own name for this job; a second " \
      "queue_run with the same clientKey in the workspace queues nothing and answers with the run the first made " \
      "(duplicate: true), so a call whose answer was lost can simply be sent again. " \
      "Operator-only (/mcp/admin): kind command queues a command session instead of an agent job -- `command` (a " \
      "shell string, run as given) in a fresh checkout of the workspace at `ref` (a branch, tag or commit, or a ref " \
      "fetched from origin such as refs/pull/N/head; default baseBranch; in a workspace with several repositories, " \
      "each repository is checked out at <checkout>/<name>, ref and baseBranch may be { name: ref } objects, and the command " \
      "starts in <checkout>), with `env`, $PANEYARD_OUT for result files " \
      "and, with port: true, a free port in $PORT. Nothing merges back. It ends with its exit status (0 done, else " \
      "failed) or at timeoutMinutes (default 60; a day for longLived or port, which are up until cancelled); " \
      "get_run shows its state, log tail, port and out files, cancel_run stops it. It needs no driver or model and " \
      "takes no agent slot."
    input_schema(
      properties: {
        task: { type: "string", description: "The job's brief. Required for an agent job; for kind command, a label (default: the command)." },
        kind: { type: "string", enum: %w[agent command], description: "agent (default): an agent session. command: a command session (operator-only), see command." },
        command: { type: "string", description: "kind command: the shell command to run (sh -c), in a checkout at ref." },
        env: { type: "object", additionalProperties: { type: "string" }, description: "kind command: environment variables for the command, on top of the runner's own." },
        port: { type: "boolean", description: "kind command: a free port in $PORT, shown by get_run. Makes it long-lived." },
        longLived: { type: "boolean", description: "kind command: a server-like command, up until cancelled or its timeout (default a day); takes no command slot." },
        ref: {
          anyOf: [ { type: "string" }, { type: "object", additionalProperties: { type: "string" } } ],
          description: "kind command: the branch, tag, commit or origin ref (refs/pull/N/head) to check out (default baseBranch). In a workspace with several repositories, an object { repository name: ref } names one per repository (the others: their baseBranch); a string is the primary repository's."
        },
        workspace: { type: "string", description: "Workspace name to queue the run in. Required from outside a run." },
        baseBranch: {
          anyOf: [ { type: "string" }, { type: "object", additionalProperties: { type: "string" } } ],
          description: "Local branch to start from and merge back into (default: the workspace's defaultBaseBranch). In a workspace with several repositories (list_workspaces' repositories), an object { repository name: branch } names one per repository, each defaulting to its own defaultBaseBranch; a string is the primary repository's."
        },
        driver: { type: "string", enum: Run::LAUNCHER_VARIANTS, description: "Which agent runs it (default claude)." },
        model: { type: "string", description: "Model id for that agent's CLI (default: the driver's default model; list_models, where offered, lists them)." },
        after: {
          type: "array", items: { type: "string" },
          description: "runIds of jobs in the same workspace and baseBranch, not failed or stopped, whose work must be merged into baseBranch before this one starts."
        },
        files: {
          type: "object", additionalProperties: { type: "string" },
          description: "Text files for the job, { name: content }, written outside its worktree into its scratch folder's brief/ and named in its prompt. A name is a relative file name (letters, digits, '.', '-', '_'), at most one directory level, nothing starting with a dot. At most #{Orchestrator::BriefFiles::MAX_FILES} files, #{Orchestrator::BriefFiles::MAX_CHARS} characters each, #{Orchestrator::BriefFiles::MAX_TOTAL_CHARS} in all."
        },
        runner: { type: "string", description: "Name of the runner (machine) to run it on; only when the operator names one." },
        instructions: { type: "string", description: "Caller instructions for the agent's prompt, as their own section after Paneyard's worktree, authorization and reporting rules and before the task. Cannot override those rules." },
        finishPolicy: { type: "string", enum: Run::FINISH_POLICIES, description: "operator_review (default): report and wait for the operator. local_handoff: authorizes local commits and a self-finish through job_finished, with no push or merge." },
        mode: { type: "string", enum: Run::EXECUTION_MODES, description: "interactive (default): a workspace in the operator's herdr. headless: a dedicated named herdr session nobody sees until they attach (get_run's session.attach)." },
        artifacts: { type: "array", items: { type: "string" }, description: "local_handoff: worktree-relative paths or globs saved as the run's artifacts when it finishes (ignored by git or not)." },
        successors: { type: "integer", description: "local_handoff: how many follow-up jobs the session may queue in a chain through job_finished (default 0)." },
        timeoutMinutes: { type: "integer", description: "End the session as failed if it still holds its slot this long after starting (headless default 240)." },
        backend: { type: "string", enum: Orchestrator::SessionBackend::BACKENDS, description: "herdr: an interactive agent in a herdr pane. process: a headless CLI process (claude -p / codex exec) with no herdr; get_run shows its transcript tail and cost, `paneyard attach` watches it live and sends it messages, and `paneyard takeover` takes it over. Default: the workspace's default, else the instance's, else herdr where the runner's herdr answers and process where it does not." },
        sessionTools: { type: "string", enum: Orchestrator::JobConfig::SESSION_TOOLS, description: "Operator-only. all (default): the job's session has every Paneyard tool. report: only report_idle, job_finished and the permission prompt; queue_run, list_runs, get_run, list_workspaces and send_session_message are not offered to it and are refused if called. A local handoff's successor inherits it." },
        extraMcpServers: { type: "array", items: { type: "string" }, description: "Operator-only. Which of the instance's extra MCP servers (PANEYARD_EXTRA_MCP_SERVERS) the job's session gets, by name; [] none. Default: all of them. Inherited by a local handoff's successor." },
        clientKey: { type: "string", description: "Your own name for this job (at most 200 characters), unique in the workspace. Asking again with the same one queues nothing: it answers with the run already queued, and duplicate: true, whatever else the second call says." },
        herdrSession: { type: "string", description: "headless only: a named herdr session shared with other headless jobs (lowercase letters, digits and hyphens; not \"default\", not starting \"pyd-\"), each job a workspace of its own in it. Started if need be and never stopped by Paneyard. Default: a session of the job's own." }
      },
      required: []
    )

    def self.call(server_context:, task: nil, workspace: nil, baseBranch: nil, driver: nil, model: nil, after: nil, runner: nil,
                  instructions: nil, finishPolicy: nil, mode: nil, artifacts: nil, successors: nil, timeoutMinutes: nil, herdrSession: nil, backend: nil, clientKey: nil, sessionTools: nil, extraMcpServers: nil,
                  kind: nil, command: nil, env: nil, port: nil, longLived: nil, ref: nil, files: nil)
      unless kind.blank? || kind == "agent"
        raise ArgumentError, "kind must be agent or command" unless kind == Orchestrator::CommandSession::KIND

        return queue_command(server_context:, task:, workspace:, baseBranch:, after:, runner:, clientKey:, timeoutMinutes:,
          command:, env:, port:, longLived:, ref:,
          agent_only: { driver:, model:, instructions:, finishPolicy:, mode:, artifacts:, successors:, herdrSession:, backend:, files:, sessionTools:, extraMcpServers: })
      end
      if [ command, env, port, longLived, ref ].any? { |value| !value.nil? }
        raise ArgumentError, "command, env, port, longLived and ref are for kind command"
      end
      raise ArgumentError, "task is required" if task.blank?

      target = WorkspaceResolution.resolve!(server_context:, workspace:, explicit: true)
      client_key = clientKey.to_s.strip.presence
      raise ArgumentError, "clientKey is at most 200 characters" if client_key && client_key.length > 200
      # Asked before: the run the first call made, and nothing new.
      if client_key && (existing = target.runs.find_by(client_key:))
        return ToolResponse.structured(answer(existing, target).merge(duplicate: true))
      end

      brief_files = Orchestrator::BriefFiles.validate!(files)
      machine = Orchestrator::RunRunner.choose!(target, runner, caller_run: WorkspaceResolution.caller_run(server_context))
      chosen_backend = Orchestrator::SessionBackend.resolve(herdr_only?(mode, herdrSession) ? backend.presence || "herdr" : backend, workspace: target, runner: machine)
      configuration = Orchestrator::JobConfig.build!(
        instructions:, finish_policy: finishPolicy, mode:, artifacts:, successors:, timeout_minutes: timeoutMinutes,
        herdr_session: herdrSession, backend: chosen_backend, session_tools: sessionTools, extra_mcp_servers: extraMcpServers,
        from_run: WorkspaceResolution.caller_run(server_context).present?
      )
      if chosen_backend == "herdr"
        refusal = herdr_refusal(machine, mode:, herdr_session: herdrSession)
        return ToolResponse.error(refusal, code: "herdr_unavailable") if refusal
      end
      requested_base, repositories = Orchestrator::RunBaseBranch.split(target, baseBranch)
      if repositories.any? && herdrSession.present?
        raise ArgumentError, "herdrSession is not supported for a job in a workspace with several repositories yet; queue it without herdrSession"
      end
      base_branch = Orchestrator::RunBaseBranch.for(target, requested_base)
      problem = Orchestrator::RunBaseBranch.problem(target, base_branch, runner: machine)
      problem = [ problem, *Orchestrator::RunBaseBranch.extra_problems(target, repositories, runner: machine) ].compact.join("\n").presence
      return ToolResponse.error(problem, code: "base_branch_invalid") if problem

      dependencies = Orchestrator::RunDependencies.validate!(after, workspace: target, base_branch:)

      run = target.runs.new(
        runner: machine,
        run_id: "run-#{Time.current.strftime('%Y%m%d-%H%M%S')}-#{SecureRandom.hex(2)}",
        task:, base_branch:, launcher_variant: driver.presence || "claude", model: model.to_s.strip.presence,
        target_root: planned_root(target, machine), status: "queued", launched_by: "mcp", dependency_run_ids: dependencies.map(&:run_id),
        client_key:, repositories:, brief_files:, **configuration
      )
      run.worktree_name = Orchestrator::GitWorktree.name_for(run)
      begin
        run.save!
      rescue ActiveRecord::RecordNotUnique
        # Two calls with one clientKey at once: the other one queued it.
        existing = client_key && target.runs.find_by(client_key:)
        raise unless existing

        return ToolResponse.structured(answer(existing, target).merge(duplicate: true))
      end
      RunDispatchJob.perform_later

      ToolResponse.structured(answer(run, target))
    rescue Orchestrator::JobConfig::Invalid, Orchestrator::SessionBackend::Invalid, Orchestrator::BriefFiles::Invalid => error
      ToolResponse.error(error.message, code: "job_config_invalid")
    rescue Orchestrator::RunDependencies::Invalid => error
      ToolResponse.error(error.message, code: "dependency_invalid")
    rescue Orchestrator::RunRunner::Invalid => error
      ToolResponse.error(error.message, code: "runner_invalid")
    rescue ArgumentError, ActiveRecord::RecordInvalid => error
      ToolResponse.error(error.message)
    end

    # kind command (Orchestrator::CommandSession): the operator's only, since
    # it runs whatever it is given on the runner.
    def self.queue_command(server_context:, task:, workspace:, baseBranch:, after:, runner:, clientKey:, timeoutMinutes:, command:, env:,
                           port:, longLived:, ref:, agent_only:)
      if WorkspaceResolution.caller_run(server_context)
        raise ArgumentError, "only the operator (/mcp/admin) can queue a command session"
      end
      given = agent_only.select { |_name, value| value.present? }.keys
      raise ArgumentError, "#{given.join(', ')} #{given.one? ? 'is' : 'are'} for an agent job, not kind command" if given.any?

      target = WorkspaceResolution.resolve!(server_context:, workspace:, explicit: true)
      client_key = clientKey.to_s.strip.presence
      raise ArgumentError, "clientKey is at most 200 characters" if client_key && client_key.length > 200
      if client_key && (existing = target.runs.find_by(client_key:))
        return ToolResponse.structured(answer(existing, target).merge(duplicate: true))
      end

      primary_ref, refs = Orchestrator::CommandSession.split_refs(target, ref)
      config = Orchestrator::CommandSession.config!(command:, env:, ref: primary_ref, refs:, port:, long_lived: longLived, timeout_minutes: timeoutMinutes)
      machine = Orchestrator::RunRunner.choose!(target, runner, caller_run: nil)
      requested_base, repositories = Orchestrator::RunBaseBranch.split(target, baseBranch)
      base_branch = Orchestrator::RunBaseBranch.for(target, requested_base)
      dependencies = Orchestrator::RunDependencies.validate!(after, workspace: target, base_branch:)
      run = target.runs.new(
        runner: machine, run_id: "run-#{Time.current.strftime('%Y%m%d-%H%M%S')}-#{SecureRandom.hex(2)}",
        task: task.presence || command, base_branch:, launcher_variant: Run::COMMAND, target_root: planned_root(target, machine),
        status: "queued", launched_by: "mcp", dependency_run_ids: dependencies.map(&:run_id), client_key:, job_config: config,
        repositories:
      )
      begin
        run.save!
      rescue ActiveRecord::RecordNotUnique
        existing = client_key && target.runs.find_by(client_key:)
        raise unless existing

        return ToolResponse.structured(answer(existing, target).merge(duplicate: true))
      end
      RunDispatchJob.perform_later
      ToolResponse.structured(answer(run, target))
    rescue Orchestrator::CommandSession::Invalid => error
      ToolResponse.error(error.message, code: "job_config_invalid")
    end

    # What queue_run says of a run: the one it just queued, or the one an
    # earlier call with the same clientKey did.
    def self.answer(run, target)
      machine = run.runner
      if run.command?
        return {
          run_id: run.run_id, kind: Orchestrator::CommandSession::KIND, workspace: target.name, runner: machine.name,
          command: run.job_config["command"], ref: Orchestrator::CommandSession.ref(run), status: run.status,
          refs: (Orchestrator::CommandSession.refs(run) if run.multi_repository?),
          long_lived: run.long_lived_command?, port: run.job_config["port"], timeout_minutes: run.timeout_minutes,
          after: run.dependency_run_ids.presence, client_key: run.client_key,
          command_capacity: { limit_per_runner: Orchestrator::CommandSession.limit,
                              in_flight: Orchestrator::CommandSession.in_flight_by_runner.fetch(machine.id, 0) }
        }.compact
      end
      response = {
        run_id: run.run_id,
        workspace: target.name,
        runner: machine.name,
        base_branch: run.base_branch,
        driver: run.launcher_variant,
        model: run.model,
        status: run.status,
        after: run.dependency_run_ids.presence,
        dependencies: Orchestrator::RunDependencies.status(run),
        # Older queued runs the dispatcher would start first, in any workspace;
        # not ones waiting or blocked on their own `after`.
        queued_behind: Orchestrator::RunQueue.ahead_count(run),
        capacity: { limit: Orchestrator::RunConcurrency.limit, in_flight: Orchestrator::RunConcurrency.in_flight }
      }
      response[:client_key] = run.client_key if run.client_key
      response[:files] = Orchestrator::BriefFiles.listing(run.brief_files) if run.brief_files.present?
      # A multi-repository job: each repository and the branch it starts from.
      response[:repositories] = run.worktrees.map { |worktree| worktree.slice("name", "base_branch") } if run.multi_repository?
      # Only for a runner with a cap of its own.
      if machine.max_concurrent_runs
        response[:runner_capacity] = { limit: machine.max_concurrent_runs, in_flight: Orchestrator::RunConcurrency.in_flight_on(machine) }
      end
      # Only for a job configured beyond the defaults (JobConfig).
      if run.headless? || run.local_handoff? || run.job_config.present?
        response.merge!(mode: run.execution_mode, finish_policy: run.finish_policy, job_config: run.job_config.presence)
      end
      # The runner has no checkout yet: it clones one when the run launches.
      response[:clones_at_launch] = true unless target.checkout_for(machine)
      response
    end

    # A headless job or a shared herdr session is herdr's own, so it never
    # picks up a default of process; only an explicit backend can clash.
    def self.herdr_only?(mode, herdr_session)
      mode.to_s == "headless" || herdr_session.present?
    end

    # A herdr-backend job on a runner whose herdr is not reachable would only
    # fail at launch with a herdr socket error: refuse it now, saying what
    # works instead. Headless and a shared herdr session are herdr's own.
    def self.herdr_refusal(machine, mode:, herdr_session:)
      feature = herdr_only?(mode, herdr_session) ? "A headless job (mode headless, herdrSession)" : "A herdr-backend job"
      instead = if herdr_only?(mode, herdr_session)
        "Nothing was queued. Start herdr there, or drop mode and herdrSession and queue it with backend process, which is headless already."
      else
        "Nothing was queued. Start herdr there, or queue it with backend process."
      end
      Orchestrator::HerdrAvailability.refusal(feature, runner: machine, instead: "#{instead} #{Orchestrator::HerdrAvailability::WITHOUT_HERDR}")
    end

    # The run's root until its worktree is made: the runner's checkout, or,
    # on a runner that clones one at launch, where that clone will go.
    def self.planned_root(workspace, runner)
      workspace.checkout_path(runner) || Orchestrator::WorkspaceCheckout.planned_path(workspace, runner) ||
        raise(ArgumentError, "runner #{runner.name.inspect} cannot check workspace #{workspace.name.inspect} out")
    end
  end
end
