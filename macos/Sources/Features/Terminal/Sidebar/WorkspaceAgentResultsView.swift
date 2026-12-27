import SwiftUI

struct WorkspaceAgentResultsView: View {
    let sessions: [WorkspaceOverview.Session]
    let open: (Ghostty.SurfaceView, WorkspaceReviewRequest?) -> Void
    let handoff: (WorkspaceHandoff) -> Void
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @State private var selection: [UUID: WorkspaceHandoff.Item] = [:]
    @State private var refresh = 0

    private var selected: [WorkspaceOverview.Session] {
        sessions.filter { session in
            guard let item = selection[session.id] else { return false }
            return item.revision == session.surface.workspaceAgent?.reviewRevision
        }
    }

    var body: some View {
        let selectedSessions = selected
        let destination = WorkspaceHandoff.project(for: selectedSessions, in: catalog)
        VStack(spacing: 0) {
            HStack {
                Button {
                    selection.removeAll()
                    refresh += 1
                } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                Spacer()
                Button("Hand Off (\(selectedSessions.count))") {
                    let selected = self.selected
                    guard let project = WorkspaceHandoff.project(for: selected, in: catalog) else { return }
                    let summaries = selected.compactMap { selection[$0.id]?.summary(for: $0) }
                    guard summaries.count == selection.count else { return }
                    handoff(.init(project: project, context: summaries.joined(separator: "\n\n")))
                }
                .disabled(destination == nil || selectedSessions.count != selection.count)
            }
            .padding(.horizontal, 14).frame(height: 42)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(sessions) { session in
                        if let agent = session.surface.workspaceAgent {
                            WorkspaceResultRow(
                                session: session, agent: agent, refresh: refresh, selection: $selection[session.id],
                                canSelect: isEligible(agent) && (selectedSessions.isEmpty || destination?.id == agent.launchProjectID),
                                open: { open(session.surface, $0) }
                            )
                            Divider()
                        }
                    }
                }
            }
        }
        .onChange(of: selectedSessions.map(\.id)) { ids in selection = selection.filter { ids.contains($0.key) } }
    }

    private func isEligible(_ agent: WorkspaceAgentSession) -> Bool {
        catalog.projects.contains { $0.id == agent.launchProjectID && $0.directory.path == agent.projectDirectory?.path }
    }
}

private struct WorkspaceResultRow: View {
    private struct Load: Equatable {
        let refresh: Int
        let revision: Int
    }

    let session: WorkspaceOverview.Session
    @ObservedObject var agent: WorkspaceAgentSession
    let refresh: Int
    @Binding var selection: WorkspaceHandoff.Item?
    let canSelect: Bool
    let open: (WorkspaceReviewRequest?) -> Void
    @ObservedObject private var commands = WorkspaceCommandsStore.shared
    @State private var loaded: WorkspaceHandoff.Item?
    @State private var failure: String?
    @State private var expanded = false

    private var review: WorkspaceAgentReview? { loaded?.review }

    var body: some View {
        let title = session.title(hidden: false)
        let request = Load(refresh: refresh, revision: agent.reviewRevision)
        let recent = loaded?.test(for: agent, in: commands)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(
                    get: { selection != nil },
                    set: { selection = $0 ? loaded : nil }
                ))
                .labelsHidden().toggleStyle(.checkbox)
                .disabled((!canSelect || loaded?.revision != request.revision || !agent.hasOriginalRoot) && selection == nil)
                .accessibilityLabel("Include in Handoff")
                Text(verbatim: title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).help(title)
                WorkspaceAgentBadge(status: agent.status)
                Text(verbatim: agent.status.phase.title).font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button { open(nil) } label: { Image(systemName: "arrow.up.right") }
                    .accessibilityLabel("Open Session").help("Open Session")
            }
            Text(verbatim: "\(agent.tool.rawValue) · \(agent.directory.path)")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(agent.directory.path)
            if let review {
                details(review)
            } else if let failure {
                Text(verbatim: failure).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            } else {
                ProgressView().controlSize(.small)
            }
            if let recent {
                Label {
                    Text(verbatim: "\(recent.name) · \(recent.status) · \(recent.date.formatted(date: .abbreviated, time: .shortened))")
                } icon: { Image(systemName: "testtube.2") }
                .font(.callout).help("Latest test command in this directory")
            } else {
                Text("No recorded test run in this directory").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .task(id: request) {
            if let selection, selection.revision == request.revision, selection.review != nil {
                loaded = selection
                return
            }
            selection = nil
            loaded = nil
            failure = nil
            do {
                let result = try await agent.readReview()
                try Task.checkCancellation()
                loaded = .init(review: result, revision: request.revision)
            } catch {
                guard !Task.isCancelled else { return }
                loaded = .init(review: nil, revision: request.revision)
                if case WorkspaceGitError.git(let message) = error, message.contains("not a git repository") {
                    failure = localized("The current directory is not in a Git worktree.")
                } else {
                    failure = error.localizedDescription
                }
            }
        }
    }

    @ViewBuilder
    private func details(_ review: WorkspaceAgentReview) -> some View {
        Label {
            Text(verbatim: review.branch).fontWeight(.medium).textSelection(.enabled)
        } icon: { Image(systemName: "arrow.triangle.branch") }
        Text("Worktree totals include changes from other sessions and edits already present at launch.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if let notice = review.historyNotice {
            Text(verbatim: notice).foregroundStyle(.orange)
        }
        if let changes = review.committed, let range = review.comparison {
            changeRow(localized("Since \(String(review.base.commit?.prefix(8) ?? ""))"), count: changes, comparison: range)
        }
        changeRow(review.localLabel, count: review.working, comparison: nil)
        if !review.untracked.isEmpty {
            Text("\(review.untracked.count) untracked files, excluded from line counts").font(.caption)
        }
        if !review.commits.isEmpty {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(review.commits) { entry in
                    Button {
                        open(.init(base: review.base, comparison: .commit(entry.id)))
                    } label: {
                        HStack {
                            Text(verbatim: String(entry.id.prefix(8))).monospaced()
                            Text(verbatim: entry.subject).lineLimit(2)
                            Spacer()
                        }
                    }
                    .buttonStyle(.link).help(entry.subject)
                }
            } label: {
                Text(review.commits.count == 100 ? localized("Latest 100 commits") : localized("\(review.commits.count) commits"))
            }
        }
    }

    private func changeRow(_ label: String, count: WorkspaceChangeCount, comparison: GitRevisionComparison?) -> some View {
        HStack(spacing: 8) {
            Button(label) {
                if let review { open(.init(base: review.base, comparison: comparison)) }
            }
            .buttonStyle(.link)
            Spacer(minLength: 0)
            Text("\(count.paths.count) files")
            Text(verbatim: "+\(count.added)  −\(count.removed)").monospacedDigit()
            if count.binary > 0 {
                Label("\(count.binary) binary files", systemImage: "doc").labelStyle(.iconOnly).help("\(count.binary) binary files")
            }
        }
    }
}
