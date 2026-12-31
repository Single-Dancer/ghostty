import AppKit

extension WorkspaceConductor {
    enum LaunchError: LocalizedError {
        case unknown

        var errorDescription: String? {
            localized("Launch status is unknown. Inspect the opened tabs before starting another task.")
        }
    }

    func propose(_ plan: WorkspaceConductorPlan) throws {
        guard valid, plan.batch == id, WorkspaceServices.shared.outputAllowed(), let owner, let surface, let agent = surface.workspaceAgent else {
            throw WorkspaceLaunchError.invalidConfiguration
        }
        // A lost response can be retried verbatim. A stale plan may never
        // replace a newer one, even when an earlier response arrives late.
        if proposal == plan || (plan.revision == revision && proposal?.tasks == plan.tasks) { return }
        let started = Set(launched.filter { !$0.value.undelivered }.keys).union(uncertain)
        guard plan.revision == revision, plan.allowsReplacing(confirmed, launched: started) else {
            throw WorkspaceLaunchError.invalidConfiguration
        }
        let proposed = try plan.prepare(
            project: project, catalog: catalog, trees: owner.sidebar.dispatchTrees(in: project),
            excluding: [surface.id, agent.instanceID, agent.taskID, conversation]
        )
        for recipient in proposed.recipients where started.contains(recipient.id) {
            if let active = launched[recipient.id], active.recipient.root != recipient.root {
                throw WorkspaceLaunchError.directoryChanged
            }
        }
        // Validation must succeed before invalidating the previous revision.
        // No MainActor suspension may separate the delivery check and cancellation.
        cancelUndelivered()
        revision += 1
        proposal = plan
        dispatch = proposed
        pending = nil
        confirmationSource = nil
        failure = nil
        publishRows()
    }

    private func owns(_ task: WorkspaceDispatch.Recipient) -> Bool {
        WorkspaceConductorPlan.owns(
            task.root.directory, in: task.tree?.directory ?? project.directory, project: project, catalog: catalog
        )
    }

    func confirm(_ plan: WorkspaceConductorPlan, from model: TerminalSidebarModel) throws {
        guard valid, proposal == plan, var dispatch, model.mode == .workspace,
              let surface, model.overviewAgents.contains(where: { $0 === surface }), !processing,
              WorkspaceServices.shared.outputAllowed() else { throw WorkspaceLaunchError.invalidConfiguration }
        try dispatch.check(in: catalog)
        guard dispatch.recipients.allSatisfy(owns) else { throw WorkspaceLaunchError.outsideProject }
        cancelUndelivered(failedOnly: true)
        let unsent = Set(dispatch.recipients.map(\.id)).subtracting(launched.keys).subtracting(uncertain)
        // Recheck at the point the PTY consumes the prompt, including async
        // worktree registration, directory recovery and native undo.
        dispatch.canStart = { [weak self, revision] in
            guard let self else { return false }
            return self.revision == revision && self.valid && self.confirmed == self.proposal
        }
        let opened = launched.compactMapValues(\.surface)
        pending = WorkspaceDependencyBatch(dispatch: dispatch, opened: opened, unsent: unsent)
        confirmed = plan
        failure = nil
        confirmationSource = model
        WorkspaceDependencyQueue.shared.register(self)
        publishRows()
    }

    // Tab groups are presentation state. Only this batch’s pinned tasks may
    // contribute evidence, including after a tab moves to its own window.
    private var dependencySessions: Set<UUID> {
        Set(launched.values.compactMap(\.sessionID))
    }

    private func participates(_ model: TerminalSidebarModel) -> Bool {
        guard let surface else { return false }
        let local = model.dependencySessionIDs
        return local.contains(surface.id) || !local.isDisjoint(with: dependencySessions)
    }

    func advance(from model: TerminalSidebarModel, open: WorkspaceDependencyQueue.Open) async {
        guard valid, !processing, let pending, !pending.pending.recipients.isEmpty,
              confirmed == proposal, model.canOpenDependencies, participates(model) else { return }
        processing = true
        defer { processing = false }
        do {
            let decisions = WorkspaceAcceptanceStore.shared
            guard let release = try await pending.prepare(in: dependencySessions, catalog: catalog, decisions: decisions) else { return }
            guard release.approvals.values.allSatisfy({ $0.item.review != nil }) else {
                throw GitChangeReadError.indexChanged
            }
            for task in release.dispatch.recipients {
                try await task.tree?.validateGit(for: project.directory)
            }
            let assignments = try await pending.assignments(release, in: catalog, decisions: decisions)
            guard valid, self.pending === pending, !Task.isCancelled, model.canOpenDependencies,
                  participates(model), release.approvals.allSatisfy({ launched[$0.key]?.agent === $0.value.agent }) else { return }
            var source = model
            for (task, prompt) in assignments {
                guard valid, self.pending === pending, !uncertain.contains(task.id), launched[task.id] == nil,
                      task.prerequisites.allSatisfy({ launched[$0]?.agent?.status.completedNormally == true }) else { continue }
                do {
                    var launch = release.dispatch
                    let approvals = release.approvals.filter { task.prerequisites.contains($0.key) }
                    let authorized = launch.canStart
                    launch.canStart = { [weak self] in
                        guard let self, authorized?() == true, self.owns(task),
                              WorkspaceServices.shared.outputAllowed() else { return false }
                        return task.prerequisites.count == approvals.count && approvals.allSatisfy { id, approval in
                            approval.item.review != nil && !approval.changed && approval.agent.status.completedNormally &&
                                self.launched[id]?.agent === approval.agent &&
                                decisions.approved(approval.item, for: approval.agent)
                        }
                    }
                    guard launch.canStart?() == true else { throw WorkspaceLaunchError.invalidConfiguration }
                    let tab = try open(source, task, prompt, launch)
                    track(task, on: tab.surface)
                    pending.didLaunch(task, on: tab.surface)
                    source = tab.model
                } catch LaunchError.unknown {
                    uncertain.insert(task.id)
                    throw LaunchError.unknown
                }
                publishRows()
            }
        } catch {
            guard valid, self.pending === pending else { return }
            failure = error.localizedDescription
            publishRows()
        }
    }

    func publishRows() {
        guard let proposal else { return }
        publish(proposal.tasks.map { task in
            if let active = launched[task.id] { return active.result() }
            if uncertain.contains(task.id) { return Result(id: task.id, state: .unknown) }
            if proposal != confirmed { return Result(id: task.id, state: .needsConfirmation) }
            let blocked = task.prerequisites.contains { launched[$0]?.result().state != .accepted }
            return Result(id: task.id, state: failure == nil || blocked ? .waiting : .failed)
        })
    }
}
