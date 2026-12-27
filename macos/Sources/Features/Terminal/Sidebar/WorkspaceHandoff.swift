import Foundation

struct WorkspaceHandoff {
    let project: WorkspaceProject
    let context: String

    struct Item {
        let review: WorkspaceAgentReview?
        let revision: Int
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
    func test(for agent: WorkspaceAgentSession, in commands: WorkspaceCommandsStore) -> WorkspaceCommandTest? {
        guard revision == agent.reviewRevision, let project = agent.launchProjectID, agent.hasOriginalRoot else { return nil }
        let root = agent.launchRoot
        // A nested repository may have a different test suite.
        if let review {
            guard root.directory.pathComponents.starts(with: review.base.root.pathComponents) else { return nil }
        } else if root.directory.path != agent.directory.path {
            return nil
        }
        return commands.latestTest(projectID: project, root: root)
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
        if let test { lines.append("\(test.name) · \(test.status) · \(test.date.formatted())") }
        return lines.joined(separator: "\n")
    }
}
