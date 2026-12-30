import SwiftUI

struct WorkspaceReviewCommentContext: View {
    let comment: WorkspaceReviewNotes.Comment

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: comment.title).fontWeight(.medium)
            Text(verbatim: comment.detail).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: comment.excerpt.context)
                .font(.system(.callout, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        }
        .textSelection(.enabled)
    }
}

struct WorkspaceReviewCommentEditor: View {
    let comment: WorkspaceReviewNotes.Comment
    let save: (WorkspaceReviewNotes.Comment) -> Void
    let cancel: () -> Void
    @State private var bodyText = ""
    @FocusState private var focused: Bool

    var body: some View {
        Text("Comment").font(.headline)
        ScrollView {
            WorkspaceReviewCommentContext(comment: comment)
        }
        .frame(maxHeight: 210)
        TextEditor(text: $bodyText)
            .accessibilityLabel("Comment")
            .font(.body)
            .padding(6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(
                    focused ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: focused ? 2 : 1
                )
            }
            .focused($focused)
            .onAppear {
                bodyText = comment.body
                focused = true
            }
        HStack {
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            Spacer()
            Button("Save Comment") {
                var draft = comment
                draft.body = bodyText
                save(draft)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}

struct WorkspaceReviewCommentRow: View {
    let comment: WorkspaceReviewNotes.Comment
    let notes: WorkspaceReviewNotes
    let version: WorkspaceReviewNotes.Version
    let edit: () -> Void
    let compare: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup {
                Text(verbatim: comment.excerpt.context).font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            } label: {
                Text(verbatim: comment.title).fontWeight(.medium)
            }
            Text(verbatim: comment.detail).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: comment.body).textSelection(.enabled)
            if let baseline = comment.baseline {
                Text("Draft pasted \(baseline.time.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
                if baseline.expired {
                    Text("The earlier file snapshot is no longer available.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if version != comment.version {
                Label("Previous version · Excluded from draft", systemImage: "clock")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button { notes.toggleResolved(comment.id) } label: {
                    StableButtonTitle(title: localized("Resolve"), alternate: localized("Reopen"), showAlternate: comment.resolved)
                }
                if let baseline = comment.baseline {
                    if !baseline.expired { Button("Compare Rework", action: compare) }
                } else {
                    if version == comment.version {
                        Button("Edit", action: edit)
                            .hidden(when: comment.resolved)
                    }
                    Button(role: .destructive) {
                        notes.removeDraft(comment.id)
                    } label: {
                        Label("Delete Comment", systemImage: "trash").labelStyle(.iconOnly)
                    }
                    .help("Delete Comment")
                }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorkspaceReviewComparison: View {
    let comment: WorkspaceReviewNotes.Comment
    let root: URL
    let back: () -> Void
    @StateObject private var navigation = WorkspaceDiffNavigation()
    @State private var diff: WorkspaceDiff?
    @State private var failure: String?

    var body: some View {
        Text(verbatim: comment.title).font(.headline).lineLimit(2).help(comment.title)
        Text("At paste → Current working tree").font(.callout).foregroundStyle(.secondary)
        Group {
            if let failure {
                Text(verbatim: failure).foregroundStyle(.red).textSelection(.enabled)
            } else if let diff {
                if diff.hunkCount == 0 {
                    GitPreviewMessage(icon: "equal", title: localized("No text differences"))
                } else {
                    WorkspaceDiffView(diff: diff, split: false, filename: comment.file.path, navigation: navigation)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: comment.id) {
            guard let baseline = comment.baseline else { return }
            do {
                diff = try await baseline.compare(comment.file.path, in: root, identity: comment.version.checkout.identity)
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        Button("Back", action: back).keyboardShortcut(.cancelAction)
    }
}
