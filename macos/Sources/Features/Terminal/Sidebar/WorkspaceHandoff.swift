import Foundation

struct WorkspaceHandoff {
    let project: WorkspaceProject
    let context: String
    var initialDraft: WorkspaceTaskDraft?

    struct Item {
        let review: WorkspaceAgentReview?
        let revision: Int
    }

    struct Selection: Identifiable {
        let id = UUID()
        let sessions: [WorkspaceOverview.Session]
        let items: [UUID: Item]
        var reassign = false

        @MainActor
        func prepare(in catalog: WorkspaceCatalog) async throws -> WorkspaceHandoff {
            for session in sessions {
                guard let item = items[session.id] else { throw WorkspaceLaunchError.directoryChanged }
                try await item.validate(for: session, in: catalog)
            }
            try Task.checkCancellation()
            guard let project = WorkspaceHandoff.project(for: sessions, in: catalog) else {
                throw WorkspaceLaunchError.directoryChanged
            }
            let summaries = sessions.compactMap { items[$0.id]?.summary(for: $0) }
            guard summaries.count == items.count else { throw WorkspaceLaunchError.directoryChanged }
            var next = WorkspaceHandoff(project: project, context: summaries.joined(separator: "\n\n"))
            if reassign {
                guard sessions.count == 1, let session = sessions.first,
                      let draft = items[session.id]?.reworkDraft(for: session) else {
                    throw WorkspaceLaunchError.directoryChanged
                }
                next.initialDraft = draft
            }
            return next
        }
    }

    // A second window can relocate the same catalog ID after selection.
    @MainActor
    static func project(for sessions: [WorkspaceOverview.Session], in catalog: WorkspaceCatalog) -> WorkspaceProject? {
        guard let id = sessions.first?.surface.workspaceAgent?.launchProjectID,
              let project = catalog.projects.first(where: { $0.id == id }),
              sessions.allSatisfy({ session in
                  guard let agent = session.surface.workspaceAgent else { return false }
                  return agent.launchProjectID == id && agent.projectDirectory?.path == project.directory.path &&
                      agent.hasOriginalRoot
              }) else { return nil }
        return project
    }
}

@MainActor
extension WorkspaceHandoff.Item {
    // Leave instructions empty so retrying always requires a new, reviewed prompt.
    func reworkDraft(for session: WorkspaceOverview.Session) -> WorkspaceTaskDraft? {
        guard let agent = session.surface.workspaceAgent, agent.status.phase.finished,
              agent.reviewRevision == revision, agent.hasOriginalRoot else { return nil }
        return WorkspaceTaskDraft(
            tool: agent.tool, name: session.title(hidden: true), checkout: agent.worktree?.directory,
            workingDirectory: agent.launchDirectory, replacingSessionID: session.id
        )
    }

    func testProject(for agent: WorkspaceAgentSession) -> UUID? {
        guard revision == agent.reviewRevision, let project = agent.launchProjectID, agent.hasOriginalRoot else { return nil }
        let root = agent.launchRoot
        // A nested repository may have a different test suite.
        if let review {
            guard root.directory.pathComponents.starts(with: review.base.root.pathComponents) else { return nil }
        } else if root.directory.path != agent.directory.path {
            return nil
        }
        return project
    }

    func test(for agent: WorkspaceAgentSession, in commands: WorkspaceCommandsStore) -> WorkspaceCommandTest? {
        guard let project = testProject(for: agent) else { return nil }
        return commands.latestTest(projectID: project, root: agent.launchRoot, for: agent, version: review?.version)
    }

    func validate(for session: WorkspaceOverview.Session, in catalog: WorkspaceCatalog) async throws {
        guard let agent = session.surface.workspaceAgent, revision == agent.reviewRevision,
              let project = WorkspaceHandoff.project(for: [session], in: catalog) else {
            throw WorkspaceLaunchError.directoryChanged
        }
        try await agent.worktree?.validateGit(for: project.directory)
        if let review {
            try await review.validate()
        } else if try await agent.reviewIfRepository() != nil {
            throw WorkspaceGitError.repositoryChanged
        }
        try Task.checkCancellation()
        guard session.surface.workspaceAgent === agent, agent.reviewRevision == revision,
              WorkspaceHandoff.project(for: [session], in: catalog)?.id == project.id else {
            throw WorkspaceLaunchError.directoryChanged
        }
    }

    func run(
        _ command: WorkspaceCommand, for session: WorkspaceOverview.Session,
        in catalog: WorkspaceCatalog, commands: WorkspaceCommandsStore
    ) async throws {
        try await validate(for: session, in: catalog)
        guard command.kind == .test, let agent = session.surface.workspaceAgent, let project = testProject(for: agent) else {
            throw WorkspaceCommandsError.changed
        }
        let origin = WorkspaceTestOrigin(agent: agent, revision: revision, version: review?.version)
        try commands.run(command, projectID: project, root: agent.launchRoot, origin: origin)
    }

    // Never copy terminal text, automatic titles or transcripts into another CLI.
    func summary(for session: WorkspaceOverview.Session) -> String? {
        guard let agent = session.surface.workspaceAgent, agent.hasOriginalRoot,
              review == nil || revision == agent.reviewRevision else { return nil }
        let test = test(for: agent, in: .shared)
        let title = session.title(hidden: true)
        var lines = ["\(agent.tool.rawValue) · \(title) · \(agent.status.phase.title)"]
        if let review {
            lines.append(localized("Worktree totals include changes from other sessions and edits already present at launch."))
            lines.append("\(review.branch) · \(review.head ?? "—")")
            if let notice = review.historyNotice { lines.append(notice) }
            if let committed = review.committed {
                lines.append(localized("Committed") + " +\(committed.added) −\(committed.removed)")
            }
            lines += review.commits.prefix(10).map { "\($0.id.prefix(8)) \($0.subject)" }
            lines.append(review.localLabel + " +\(review.working.added) −\(review.working.removed)")
            let files = review.working.paths + review.untracked + (review.committed?.paths ?? [])
            var seen = Set<Data>()
            let paths = files.filter { seen.insert(Data($0.utf8)).inserted }
            lines += paths.prefix(20)
            if review.commits.count > 10 || paths.count > 20 {
                lines.append(localized("Partial summary. See Git for the full list."))
            }
        }
        if let test, test.scope != .directory {
            lines.append("\(test.scope.title) · \(test.name) · \(test.status) · \(test.date.formatted())")
        }
        return lines.joined(separator: "\n")
    }
}
