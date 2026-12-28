import SwiftUI

extension WorkspaceGitPreview {
    // Native windows can independently open previews of the same repository.
    private static var writing = Set<String>()

    var operations: WorkspaceGitOperations? {
        guard comparison == nil, let snapshot, snapshot.revisions == nil, let identity,
              failure == nil, !loading, !busy, !stopped else { return nil }
        var operations = WorkspaceGitOperations(snapshot: snapshot, identity: identity)
        if let selected, selected.readsWorkingFile, let text {
            operations.reviewedText = (selected, text.new)
        }
        return operations
    }

    var showsCommitPanel: Bool {
        guard comparison == nil, !showingHistory, let snapshot, failure == nil else { return false }
        return !snapshot.files.isEmpty || !commitMessage.isEmpty
    }

    var canCommit: Bool {
        !showingHistory && operations?.snapshot.canCommit == true && !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func commit() {
        guard canCommit else { return }
        perform(.commit(commitMessage))
    }

    func perform(_ action: WorkspaceGitOperations.Action, removalTarget: WorkspaceGitOperations? = nil) {
        guard var operations else { return }
        if let removalTarget {
            guard case .remove = action, removalTarget.identity == operations.identity,
                  removalTarget.snapshot.root.path == operations.snapshot.root.path else {
                operationError = WorkspaceGitError.repositoryChanged
                return
            }
            operations = removalTarget
        }
        let repository = operations.identity.commonDirectory.path
        guard Self.writing.insert(repository).inserted else {
            operationError = WorkspaceGitError.gitMessage("Another Git operation is running in this repository.")
            return
        }
        busy = true
        operationError = nil
        result = nil
        Task {
            do {
                try await operations.perform(action)
                switch action {
                case .commit:
                    commitMessage = ""
                    result = "Committed staged changes."
                case .push: result = "Push completed."
                case .pull: result = "Pull completed."
                case .merge: result = "Branch is up to date."
                case .remove: result = "Worktree removed. Branch kept."
                case .index, .hunk: break
                }
            } catch {
                operationError = error
            }
            Self.writing.remove(repository)
            busy = false
            if !stopped { refresh() }
        }
    }

    var hunkAction: WorkspaceDiffView.HunkAction? {
        guard !showingHistory, let file = selected, canApplyHunks, !ignoringWhitespace, operations != nil else { return nil }
        let label = file.group == .staged ? localized("Unstage Hunk") : localized("Stage Hunk")
        return .init(title: label) { [weak self, revision] index in
            self?.changeHunk(index, file: file, revision: revision)
        }
    }

    func changeHunk(_ index: Int, file: GitChangeFile, revision: Int) {
        guard selected == file, canApplyHunks, !ignoringWhitespace, self.revision == revision,
              case .diff(let diff) = detail else { return }
        perform(.hunk(file, diff, index))
    }
}

struct GitCommitPanel: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview
    let focused: FocusState<WorkspaceGitPreview.Focus?>.Binding

    var body: some View {
        VStack(spacing: 7) {
            HStack(alignment: .top, spacing: 2) {
                TextField("Commit message", text: $review.commitMessage,
                          prompt: Text("Commit message").foregroundColor(.secondary), axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(2...5)
                    .focused(focused, equals: .commit)
                    .padding(.vertical, 8)
                GitMessageMenu(review: review)
                    .padding(.top, 6)
            }
            .padding(.leading, 9).padding(.trailing, 3)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                let editing = focused.wrappedValue == .commit
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(editing ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: editing ? 2 : 1)
                    .allowsHitTesting(false)
            }
            HStack {
                let count = review.snapshot?.staged.count ?? 0
                Text(localized("Staged: \(count)"))
                    .font(.callout).foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: 2)
                Button("Commit") { review.commit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!review.canCommit)
                    .help("Commit all staged changes (⌘Return)")
            }
            .frame(minHeight: 28)
        }
        .padding(.horizontal, 10).padding(.bottom, 10)
        .disabled(review.busy)
    }
}

extension GitChangeFile {
    var canChangeIndex: Bool { group != .conflict && group != .committed && !path.hasSuffix("/") }
}

struct GitIndexButton: View {
    enum Placement { case group, row, toolbar }

    @ObservedObject private var language = InterfaceLanguageStore.shared
    let files: [GitChangeFile]
    @ObservedObject var review: WorkspaceGitPreview
    let placement: Placement

    private func changeIndex() {
        review.perform(.index(files))
    }

    var body: some View {
        if let file = files.first, file.canChangeIndex {
            let unstage = file.group == .staged
            let action = unstage ? localized("Unstage") : localized("Stage")
            let help = placement == .group
                ? (unstage ? localized("Unstage listed files") : localized("Stage listed files"))
                : localized("\(action) \(file.path)")
            Group {
                switch placement {
                case .group:
                    Button(unstage ? localized("Unstage Group") : localized("Stage Group"), action: changeIndex)
                        .font(.callout).buttonStyle(.borderless)
                        .foregroundStyle(.tint).frame(minHeight: 28)
                case .row:
                    Button(action: changeIndex) {
                        Image(systemName: unstage ? "minus" : "plus")
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                case .toolbar:
                    Button(unstage ? localized("Unstage File") : localized("Stage File"), action: changeIndex)
                        .buttonStyle(.bordered)
                }
            }
            .lineLimit(1).fixedSize()
            .accessibilityLabel(help).help(help)
            .disabled(review.operations == nil)
        }
    }
}

struct GitOperationNotice: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview

    var body: some View {
        if review.busy {
            ProgressView("Running Git operation…").controlSize(.small)
                .frame(maxWidth: .infinity, minHeight: 34)
        } else if let result = review.result {
            HStack {
                Image(systemName: "checkmark.circle").foregroundStyle(.green)
                Text(localized(result))
                Spacer()
                Button { review.result = nil } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Close")
            }
            .padding(.horizontal, 12).frame(minHeight: 30)
            .background(Color.green.opacity(0.10))
        }
    }
}
