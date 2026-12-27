import SwiftUI

struct WorkspaceAgentResultsView: View {
    let sessions: [WorkspaceOverview.Session]
    let open: (Ghostty.SurfaceView, WorkspaceReviewRequest?) -> Void
    let handoff: (WorkspaceHandoff) -> Void
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @State private var selection: [UUID: WorkspaceHandoff.Item] = [:]
    @State private var refresh = 0
    @State private var integration: Request?
    @State private var repair: WorkspaceHandoff?
    @State private var pending: Request?
    @State private var failure: String?

    private typealias Request = WorkspaceHandoff.Selection

    private var selected: [WorkspaceOverview.Session] {
        sessions.filter { session in
            guard let item = selection[session.id] else { return false }
            return item.revision == session.surface.workspaceAgent?.reviewRevision
        }
    }

    var body: some View {
        let selectedSessions = selected
        let destination = WorkspaceHandoff.project(for: selectedSessions, in: catalog)
        let ready = destination != nil && selectedSessions.count == selection.count
        VStack(spacing: 0) {
            HStack {
                Button(action: reload) { Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
                    .help("Refresh")
                if pending != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("Merge…") {
                    integration = Request(sessions: selectedSessions, items: selection)
                }
                .disabled(!ready || !selectedSessions.contains { $0.surface.workspaceAgent?.worktree != nil })
                Button("Hand Off (\(selectedSessions.count))") {
                    pending = Request(sessions: selectedSessions, items: selection)
                }
                .disabled(!ready)
            }
            .padding(.horizontal, 14).frame(height: 42)
            if let failure {
                Text(verbatim: failure).foregroundStyle(.red).lineLimit(3).help(failure).padding(.horizontal, 14)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(sessions) { session in
                        if let agent = session.surface.workspaceAgent {
                            WorkspaceResultRow(
                                session: session, agent: agent, refresh: refresh, selection: $selection[session.id],
                                canSelect: isEligible(agent) && (selectedSessions.isEmpty || destination?.id == agent.launchProjectID),
                                open: { open(session.surface, $0) },
                                reassign: { pending = Request(sessions: [session], items: [session.id: $0], reassign: true) }
                            )
                            Divider()
                        }
                    }
                }
            }
        }
        .disabled(pending != nil)
        .sheet(item: $integration, onDismiss: finishIntegration) { request in
            WorkspaceIntegrationView(sessions: request.sessions) { draft in
                repair = draft
                integration = nil
            }
        }
        .task(id: pending?.id) {
            guard let pending else { return }
            defer { self.pending = nil }
            do {
                handoff(try await pending.prepare(in: catalog))
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .onChange(of: selectedSessions.map(\.id)) { ids in selection = selection.filter { ids.contains($0.key) } }
    }

    private func finishIntegration() {
        reload()
        guard let repair else { return }
        self.repair = nil
        handoff(repair)
    }

    private func reload() {
        failure = nil
        selection.removeAll()
        refresh += 1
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
    let reassign: (WorkspaceHandoff.Item) -> Void
    @State private var loaded: WorkspaceHandoff.Item?
    @State private var failure: String?
    @State private var expanded = false

    private var review: WorkspaceAgentReview? { loaded?.review }

    var body: some View {
        let title = session.title(hidden: false)
        let request = Load(refresh: refresh, revision: agent.reviewRevision)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(
                    get: { selection != nil },
                    set: { selection = $0 ? loaded : nil }
                ))
                .labelsHidden().toggleStyle(.checkbox)
                .disabled((!canSelect || loaded?.revision != request.revision || !agent.hasOriginalRoot) && selection == nil)
                .accessibilityLabel("Select Task")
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
            if let loaded, loaded.revision == request.revision {
                WorkspaceAcceptanceView(
                    session: session, agent: agent, item: loaded,
                    open: { open(nil) }, reassign: { reassign(loaded) }
                )
                .id(refresh)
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
                loaded = try await WorkspaceAcceptanceStore.shared.read(for: agent, revision: request.revision)
                if loaded?.review == nil { failure = localized("The current directory is not in a Git worktree.") }
            } catch {
                guard !Task.isCancelled, request.revision == agent.reviewRevision else { return }
                failure = error.localizedDescription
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
        WorkspaceReviewNotesResultButton(agent: agent, review: review, notes: .forAgent(agent), open: open)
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
