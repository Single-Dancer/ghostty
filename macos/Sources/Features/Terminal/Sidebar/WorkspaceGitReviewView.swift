import SwiftUI

struct GitReviewHeader: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview

    var body: some View {
        if let snapshot = review.snapshot, let pair = snapshot.revisions, !review.loading, review.failure == nil {
            VStack(alignment: .leading, spacing: 5) {
                switch pair.kind {
                case .commit(let subject, let merge):
                    if !subject.isEmpty {
                        Text(verbatim: subject).lineLimit(2).fontWeight(.medium).help(subject)
                    }
                    if merge {
                        Text("Compared with first parent").font(.caption).foregroundStyle(.secondary)
                    }
                case .branch(let name, let target, let ahead, let behind):
                    Text(localized("Compared with \(name)")).lineLimit(1).truncationMode(.middle)
                        .fontWeight(.medium).help("\(name) · \(target)")
                    Text(localized("\(ahead) ahead, \(behind) behind")).monospacedDigit()
                    Text("Changes since common ancestor").font(.caption).foregroundStyle(.secondary)
                case .range:
                    EmptyView()
                }
                Text(verbatim: "\(pair.oldLabel) → \(pair.newLabel)")
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if !snapshot.files.isEmpty {
                    let count = review.reviewedFiles.count
                    let label = localized("Reviewed \(count) of \(snapshot.files.count)")
                    ProgressView(value: Double(count), total: Double(snapshot.files.count)) {
                        Text(label).font(.callout).monospacedDigit()
                    }
                    .progressViewStyle(.linear).padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.bottom, 12)
        }
    }
}

struct GitReviewedButton: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview
    let file: GitChangeFile

    var body: some View {
        let marked = review.reviewedFiles.contains(file.id)
        let label = marked ? localized("Mark as unreviewed") : localized("Mark as reviewed")
        Button {
            review.toggleReviewed(file)
        } label: {
            Image(systemName: marked ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(marked ? Color.accentColor : Color.secondary)
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .accessibilityLabel(label).accessibilityValue(file.path).help(label)
        .disabled(review.loading || review.failure != nil)
    }
}

/// Remote-tracking refs are local. A stale or unreadable remote must not
/// prevent access to local branch and worktree actions.
struct GitTrackingBranches: View {
    let operations: WorkspaceGitOperations
    let open: (GitRevisionComparison) -> Void
    @State private var names: [String]?
    @State private var error: Error?
    @State private var retry = 0

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if let error {
                Text(verbatim: error.localizedDescription).foregroundStyle(.secondary)
                Button("Retry") { retry += 1 }
            } else if names == nil {
                ProgressView().controlSize(.small).padding(10)
            } else if let names, !names.isEmpty {
                Text("Remote-Tracking Branches").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.top, 10)
                ForEach(names, id: \.self) { name in
                    HStack {
                        Text(verbatim: name).lineLimit(1).truncationMode(.middle).help(name)
                        Spacer()
                        Button("Compare") { open(.upstream(name)) }.controlSize(.small)
                            .disabled(operations.snapshot.head == "(initial)")
                    }
                    .padding(.vertical, 8)
                    Divider()
                }
            }
        }
        .task(id: retry) {
            error = nil
            do {
                let branches = try await operations.trackingBranches()
                guard !Task.isCancelled else { return }
                names = branches
            } catch {
                if !Task.isCancelled { self.error = error }
            }
        }
    }
}

/// The list is a convenience, not the limit on which commits can be compared.
struct GitHistoryView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let entries: [GitHistoryEntry]
    let open: (GitRevisionComparison) -> Void
    @State private var from = ""
    @State private var to = ""

    private var comparison: GitRevisionComparison? {
        let base = from.trimmingCharacters(in: .whitespacesAndNewlines)
        let tip = to.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || tip.isEmpty {
            let id = base.isEmpty ? tip : base
            return GitRevisionComparison.isCommitID(id) ? .commit(id) : nil
        }
        guard GitRevisionComparison.isCommitID(base), GitRevisionComparison.isCommitID(tip) else { return nil }
        return .range(from: base, to: tip)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                TextField("From SHA", text: $from)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                TextField("To SHA", text: $to)
                Button(from.isEmpty != to.isEmpty ? localized("View") : localized("Compare")) {
                    if let comparison { open(comparison) }
                }
                .disabled(comparison == nil)
                .fixedSize()
            }
            .controlSize(.small)
            .onSubmit { if let comparison { open(comparison) } }
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        row(entry)
                        Divider()
                    }
                }
                .padding(.horizontal, 14)
            }
        }
    }

    private func row(_ entry: GitHistoryEntry) -> some View {
        HStack(spacing: 6) {
            Button { open(.commit(entry.id)) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: entry.subject).fontWeight(.medium).lineLimit(2)
                    HStack {
                        Text(verbatim: String(entry.id.prefix(8))).monospaced()
                        Text(verbatim: entry.author).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text(verbatim: entry.date)
                    }.font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("View Commit Changes").help(entry.subject)
            Menu {
                Button("Use as Base") { from = entry.id }
                Button("Use as Tip") { to = entry.id }
                Divider()
                Button("Copy Commit ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.id, forType: .string)
                }
            } label: { Image(systemName: "ellipsis.circle").frame(width: 28, height: 28) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Commit Actions")
        }
    }
}
