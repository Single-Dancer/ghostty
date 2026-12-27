import SwiftUI

struct GitRepositoryMenu: View {
    @ObservedObject var review: WorkspaceGitPreview
    let availableSize: CGSize
    @State private var page: GitReferenceSheet.Page?
    @State private var pendingReview: GitRevisionComparison?
    @State private var request: GitConfirmation?
    @State private var preparingPush = false

    var body: some View {
        Menu {
            Button { page = .history } label: { Label("Commit History", systemImage: "clock") }
            Button { page = .branches } label: { Label("Branches & Worktrees", systemImage: "arrow.triangle.branch") }
            Button { page = .worktrees } label: { Label("Manage Worktrees…", systemImage: "square.stack.3d.up") }
            Divider()
            if let snapshot = review.snapshot, let upstream = snapshot.upstream {
                Button {
                    request = .init(title: localized("Pull"), message: localized("Fast-forward \(snapshot.branch) from \(upstream)?"), action: .pull)
                } label: { Label("Pull", systemImage: "arrow.down") }
                Button {
                    preparingPush = true
                } label: { Label("Push", systemImage: "arrow.up") }
            } else {
                Text("No remote upstream")
            }
        } label: {
            Group {
                if preparingPush {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "ellipsis.circle")
                }
            }.frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Git Operations").help("Git Operations")
        .disabled(review.operations == nil || preparingPush)
        .task(id: preparingPush) {
            guard preparingPush else { return }
            defer { preparingPush = false }
            guard let operations = review.operations else { return }
            do {
                let target = try await operations.pushTarget()
                guard !Task.isCancelled, review.operations != nil else { return }
                request = .init(title: localized("Push"), message: target.confirmationMessage, action: .push(target))
            } catch {
                if !Task.isCancelled { review.operationError = error }
            }
        }
        .alert(item: $request) { $0.alert(for: review) }
        .sheet(item: $page, onDismiss: openPendingReview) { selected in
            if let operations = review.operations {
                GitReferenceSheet(review: review, operations: operations, page: selected, availableSize: availableSize) {
                    pendingReview = $0
                    page = nil
                }
            }
        }
    }

    private func openPendingReview() {
        guard let pendingReview else { return }
        self.pendingReview = nil
        review.showComparison(pendingReview)
    }
}

private struct GitConfirmation: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let action: WorkspaceGitOperations.Action
    var removalTarget: WorkspaceGitOperations?

    @MainActor func alert(for review: WorkspaceGitPreview, dismiss: (() -> Void)? = nil) -> Alert {
        let run = {
            dismiss?()
            review.perform(action, removalTarget: removalTarget)
        }
        let button: Alert.Button
        if case .remove = action {
            button = .destructive(Text(title), action: run)
        } else {
            button = .default(Text(title), action: run)
        }
        return Alert(title: Text(title), message: Text(message), primaryButton: button, secondaryButton: .cancel())
    }
}

struct GitReferenceSheet: View {
    enum Page: String, Identifiable {
        case history, branches, worktrees
        var id: String { rawValue }
    }

    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview
    let operations: WorkspaceGitOperations
    @State var page: Page
    let availableSize: CGSize
    let open: (GitRevisionComparison) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [GitHistoryEntry] = []
    @State private var branches: [GitLocalBranch] = []
    @State private var worktrees: [WorkspaceWorktreeEntry] = []
    @State private var refresh = UUID()
    @State private var loading = true
    @State private var error: Error?
    @State private var request: GitConfirmation?

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if availableSize.width < 390 {
                    pages.pickerStyle(.menu)
                } else {
                    pages.pickerStyle(.segmented)
                }
            }
            .labelsHidden().padding(14)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Label(displayedBranch, systemImage: "arrow.triangle.branch")
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                if page == .worktrees {
                    Button("Refresh") { refresh = UUID() }.disabled(loading)
                }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: min(520, max(250, availableSize.width - 40)),
               height: min(420, max(230, availableSize.height - 40)))
        .interfaceLanguage()
        .task(id: page.rawValue + refresh.uuidString) { await load() }
        .alert(item: $request) { $0.alert(for: review) { dismiss() } }
    }

    private var displayedBranch: String {
        if page == .worktrees, let target = worktrees.first?.target { return target.snapshot.branch }
        return operations.snapshot.branch
    }

    private var pages: some View {
        Picker("Git Operations", selection: $page) {
            Text("Commit History").tag(Page.history)
            Text("Branches").tag(Page.branches)
            Text("Worktrees").tag(Page.worktrees)
        }
    }

    @ViewBuilder private var content: some View {
        if loading {
            ProgressView().controlSize(.small)
        } else if let error {
            VStack {
                Text(verbatim: error.localizedDescription)
                Button("Retry") { Task { await load() } }
            }.padding()
        } else if page == .worktrees {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(worktrees) { entry in
                        WorkspaceWorktreeRow(entry: entry, operations: operations) { branch, identity in
                            request = .init(
                                title: localized("Remove Worktree"),
                                message: localized("Remove the directory \(branch.checkout)? The branch \(branch.id) will be kept."),
                                action: .remove(branch, expected: identity), removalTarget: entry.target
                            )
                        }
                        Divider()
                    }
                }.padding(.horizontal, 16)
            }.id(refresh)
        } else if page == .history {
            if entries.isEmpty {
                Text("No commits yet").foregroundStyle(.secondary)
            } else {
                GitHistoryView(entries: entries, open: open)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(branches) { branch in
                        branchRow(branch).padding(.vertical, 10)
                        Divider()
                    }
                    GitTrackingBranches(operations: operations, open: open)
                }.padding(.horizontal, 16)
            }
        }
    }

    private func branchRow(_ branch: GitLocalBranch) -> some View {
        let current = branch.id == operations.snapshot.branch
        return HStack {
            Image(systemName: current ? "checkmark" : "arrow.triangle.branch")
                .foregroundStyle(current ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: branch.id).fontWeight(.medium).truncationMode(.middle)
                HStack {
                    Text(verbatim: String(branch.commit.prefix(8))).monospaced()
                    if !branch.checkout.isEmpty {
                        Text(verbatim: branch.checkout).truncationMode(.head).help(branch.checkout)
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1)
            Spacer()
            if !current {
                Button("Compare") { open(.branch(branch.id)) }
                    .controlSize(.small)
                    .disabled(operations.snapshot.head == "(initial)")
                Menu {
                    Button("Merge into Current Branch…") {
                        request = .init(title: localized("Merge"), message: localized("Fast-forward \(operations.snapshot.branch) to \(branch.id)?"), action: .merge(branch))
                    }
                    if !branch.checkout.isEmpty && branch.checkout != operations.identity.commonDirectory.deletingLastPathComponent().path {
                        Button("Manage Worktrees…") { page = .worktrees }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Branch Actions")
            }
        }
    }

    private func load() async {
        loading = true
        error = nil
        do {
            switch page {
            case .history: entries = try await operations.history()
            case .branches: branches = try await operations.branches()
            case .worktrees: worktrees = try await operations.worktrees()
            }
        } catch {
            if !Task.isCancelled { self.error = error }
        }
        if !Task.isCancelled { loading = false }
    }
}
