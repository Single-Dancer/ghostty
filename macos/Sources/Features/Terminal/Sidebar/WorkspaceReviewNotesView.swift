import SwiftUI

struct WorkspaceReviewNotesResultButton: View {
    let agent: WorkspaceAgentSession
    let review: WorkspaceAgentReview
    @ObservedObject var notes: WorkspaceReviewNotes
    let open: (WorkspaceReviewRequest?) -> Void

    var body: some View {
        let version = WorkspaceReviewNotes.Version(
            conversation: agent.sessionID, taskID: agent.taskID,
            checkout: review.version, revisions: nil
        )
        let comments = notes.visible(in: version)
        if !comments.isEmpty {
            let unresolved = comments.filter { !$0.resolved }
            Button {
                let draft = unresolved.last { $0.baseline == nil && $0.version.checkout == review.version }
                open(.init(base: review.base, comparison: draft?.version.comparison, showComments: true))
            } label: {
                Label("Review Comments (\(unresolved.count))", systemImage: "text.bubble")
            }
            .buttonStyle(.link)
        }
    }
}

struct WorkspaceDiffCommentButton: View {
    @ObservedObject var navigation: WorkspaceDiffNavigation

    var body: some View {
        Button { navigation.addComment() } label: {
            Image(systemName: "plus.bubble").frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .accessibilityLabel("Add Comment…")
        .help("Select one or more lines to add a comment.")
        .disabled(!navigation.hasSelection)
    }
}

struct WorkspaceReviewNotesButton: View {
    @ObservedObject var review: WorkspaceGitPreview
    @ObservedObject var notes: WorkspaceReviewNotes
    let target: WorkspaceReviewTarget

    var body: some View {
        let count = notes.visible(in: target.version).filter { !$0.resolved }.count
        Button {
            review.notesSheet = .init(target: target)
        } label: {
            HStack(spacing: 6) {
                Label("Review Comments", systemImage: "text.bubble").lineLimit(1)
                Spacer(minLength: 0)
                if count > 0 {
                    Text(verbatim: String(count)).monospacedDigit().foregroundStyle(Color.accentColor)
                }
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
            }
            .font(.callout)
            .frame(maxWidth: .infinity, minHeight: 28)
            .contentShape(Rectangle())
        }
        .padding(.horizontal, 14).padding(.bottom, 6)
        .disabled(review.busy)
    }
}

struct WorkspaceReviewNotesView: View {
    private typealias Comment = WorkspaceReviewNotes.Comment

    let review: WorkspaceGitPreview
    let sidebar: TerminalSidebarModel
    let target: WorkspaceReviewTarget
    @ObservedObject private var agent: WorkspaceAgentSession
    @ObservedObject private var notes: WorkspaceReviewNotes
    @State private var draft: Comment?
    @State private var comparison: Comment?
    @State private var proposal: WorkspaceReviewNotes.Proposal?
    @State private var pending: Task<Void, Never>?
    @State private var failure: String?

    init(review: WorkspaceGitPreview, sidebar: TerminalSidebarModel, sheet: WorkspaceGitPreview.NotesSheet) {
        self.review = review
        self.sidebar = sidebar
        target = sheet.target
        agent = sheet.target.agent
        notes = sheet.target.notes
        _draft = State(initialValue: sheet.draft)
    }

    var body: some View {
        let size = sidebar.current.window?.contentLayoutRect.size ?? CGSize(width: 700, height: 560)
        VStack(alignment: .leading, spacing: 12) {
            if let draft {
                WorkspaceReviewCommentEditor(comment: draft, save: save, cancel: cancelEditor)
            } else if let comparison {
                WorkspaceReviewComparison(comment: comparison, root: target.snapshot.root) { self.comparison = nil }
            } else if let proposal {
                preview(proposal)
            } else {
                list
            }
            if let failure {
                Text(verbatim: failure).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    .lineLimit(3).help(failure)
            }
        }
        .padding(16)
        .frame(width: min(680, max(280, size.width - 36)), height: min(540, max(260, size.height - 60)))
        .buttonStyle(.automatic)
        .interactiveDismissDisabled(draft != nil || pending != nil)
        .onDisappear { pending?.cancel() }
        .interfaceLanguage()
    }

    private var list: some View {
        let comments = notes.visible(in: target.version)
        let pending = notes.pending(in: target.version)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Review Comments").font(.headline)
            recipient
            Divider()
            if comments.isEmpty {
                GitPreviewMessage(icon: "plus.bubble", title: localized("Select one or more lines to add a comment."),
                                  detail: localized("Right-click a line or use the comment button in the diff toolbar."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(comments) { comment in
                            WorkspaceReviewCommentRow(comment: comment, notes: notes, version: target.version,
                                                      edit: { draft = comment }, compare: { comparison = comment })
                            Divider()
                        }
                    }
                }
            }
            if !pending.isEmpty { availability }
            HStack {
                Button("Close") { review.notesSheet = nil }.keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
                Button("Preview Rework (\(pending.count))") {
                    do {
                        failure = nil
                        proposal = try .init(version: target.version, comments: pending)
                    } catch {
                        failure = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(pending.isEmpty)
            }
        }
    }

    private var recipient: some View {
        Text(verbatim: target.recipient).lineLimit(2).truncationMode(.middle).help(target.recipient)
            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
    }

    @ViewBuilder private var availability: some View {
        if !target.current {
            Text("The task changed. Refresh to review the latest version.").font(.callout).foregroundStyle(.secondary)
        } else if !agent.canReceiveReviewDraft {
            Text("The original agent must be idle and ready for input.").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func preview(_ proposal: WorkspaceReviewNotes.Proposal) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Request Changes").font(.headline)
            recipient
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(proposal.comments) { comment in
                        WorkspaceReviewCommentContext(comment: comment)
                        Text(verbatim: comment.body)
                        Divider()
                    }
                    DisclosureGroup("Exact Draft") {
                        Text(verbatim: proposal.prompt).font(.system(.callout, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .textSelection(.enabled)
            }
            Text("Only this draft will be pasted. Review the input and press Return in the terminal to submit it.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            availability
            HStack {
                Button("Back") {
                    self.proposal = nil
                    failure = nil
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                if pending != nil { ProgressView().controlSize(.small) }
                Button("Paste into Agent") { paste(proposal) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!target.current || !agent.canReceiveReviewDraft)
            }
            .disabled(pending != nil)
        }
    }

    private func paste(_ proposal: WorkspaceReviewNotes.Proposal) {
        guard pending == nil else { return }
        failure = nil
        pending = Task {
            defer { pending = nil }
            do {
                try await target.paste(proposal, in: sidebar, preview: review)
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private func save(_ comment: Comment) {
        do {
            guard target.current else { throw GitChangeReadError.indexChanged }
            let editing = notes.comments.contains { $0.id == comment.id }
            try notes.save(comment)
            failure = nil
            if editing { draft = nil } else { review.notesSheet = nil }
        } catch {
            failure = error.localizedDescription
        }
    }

    private func cancelEditor() {
        failure = nil
        if let draft, notes.comments.contains(where: { $0.id == draft.id }) {
            self.draft = nil
        } else {
            review.notesSheet = nil
        }
    }
}
