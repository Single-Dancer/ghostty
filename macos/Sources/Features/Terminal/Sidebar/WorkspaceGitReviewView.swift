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
struct GitHistoryComparison: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let open: (GitRevisionComparison) -> Void
    @Binding var from: String
    @Binding var to: String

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
        HStack(spacing: 5) {
            TextField("From SHA", text: $from)
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            TextField("To SHA", text: $to)
            Button {
                if let comparison { open(comparison) }
            } label: {
                StableButtonTitle(title: localized("Compare"), alternate: localized("View"), showAlternate: from.isEmpty != to.isEmpty)
            }
            .buttonStyle(.bordered).disabled(comparison == nil)
            .fixedSize()
        }
        .controlSize(.small)
        .onSubmit { if let comparison { open(comparison) } }
        .padding(12)
    }
}
