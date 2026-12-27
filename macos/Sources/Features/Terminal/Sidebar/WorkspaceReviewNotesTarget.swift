import AppKit

/// Freeze the session and the Git snapshot independently of the active tab.
@MainActor
struct WorkspaceReviewTarget {
    struct Origin {
        weak var surface: Ghostty.SurfaceView?
        weak var agent: WorkspaceAgentSession?
        let base: WorkspaceReviewBase?
    }

    let origin: Origin
    let agent: WorkspaceAgentSession
    let notes: WorkspaceReviewNotes
    let version: WorkspaceReviewNotes.Version
    let snapshot: GitChangeSnapshot

    static func capture(
        _ origin: Origin, snapshot: GitChangeSnapshot, identity: WorkspaceCheckoutIdentity
    ) async throws -> Self? {
        guard let agent = origin.agent, agent.hasOriginalRoot else { return nil }
        let base: WorkspaceReviewBase
        if let known = origin.base {
            base = known
        } else {
            guard case .success(let original) = await agent.reviewBase.result else { return nil }
            base = original
        }
        guard snapshot.root.path == base.root.path, identity == base.identity else { return nil }
        let taskID = agent.taskID
        let conversation = agent.sessionID
        let current = snapshot.revisions == nil ? snapshot : try await WorkspaceGitChanges.snapshot(in: base.root)
        let checkout = try await WorkspaceAcceptanceVersion(snapshot: current, identity: identity)
        let version = WorkspaceReviewNotes.Version(
            conversation: conversation, taskID: taskID, checkout: checkout, revisions: snapshot.revisions
        )
        guard current.root.path == base.root.path, try WorkspaceCheckoutIdentity(base.root) == identity else {
            throw WorkspaceGitError.invalidWorktree
        }
        return Self(origin: origin, agent: agent, notes: .forAgent(agent), version: version, snapshot: current)
    }

    var current: Bool {
        origin.surface?.workspaceAgent === agent && agent.sessionID == version.conversation && agent.taskID == version.taskID &&
            agent.hasOriginalRoot
    }

    var recipient: String {
        let name = origin.surface?.titleOverride.map { "\($0) · " } ?? ""
        return "\(name)\(agent.tool.rawValue) · \(version.taskID.uuidString.prefix(8)) · \(agent.directory.path)"
    }

    private func recipient(in sidebar: TerminalSidebarModel, preview: WorkspaceGitPreview) throws -> Ghostty.SurfaceView {
        guard current, agent.canReceiveReviewDraft, let surface = origin.surface,
              surface.id == preview.source, surface.workspaceSession.projectID == agent.launchProjectID,
              sidebar.mode == .workspace, sidebar.gitPreview === preview, preview.reviewTarget?.version == version,
              !preview.stopped, !preview.loading, !preview.busy, preview.notesSheet != nil,
              let window = sidebar.current.window, window.attachedSheet?.isKeyWindow == true,
              surface.window === window, window.terminalController?.surfaceTree.contains(surface) == true else {
            throw WorkspaceGitError.gitMessage("The original agent is no longer ready. Refresh and check the session.")
        }
        return surface
    }

    func paste(
        _ proposal: WorkspaceReviewNotes.Proposal, in sidebar: TerminalSidebarModel, preview: WorkspaceGitPreview
    ) async throws {
        guard proposal.version == version else { throw GitChangeReadError.indexChanged }
        let surface = try recipient(in: sidebar, preview: preview)
        try notes.validate(proposal)
        // The draft survives status changes, but a paste must finish on the
        // same live revision that authorized this particular action.
        let revision = agent.reviewRevision
        let review = try await agent.readReview()
        guard review.version == version.checkout else { throw GitChangeReadError.indexChanged }
        let item = WorkspaceHandoff.Item(review: review, revision: revision)
        let baselines = try await WorkspaceReviewBaseline.capture(proposal.comments, in: snapshot)
        try await item.validate(for: .init(surface: surface, number: 1), in: .shared)
        try Task.checkCancellation()
        try notes.validate(proposal)
        let original = try recipient(in: sidebar, preview: preview)
        guard original === surface, let terminal = original.surfaceModel else { throw WorkspaceLaunchError.directoryChanged }
        terminal.pasteText(proposal.prompt)
        notes.record(proposal, baselines: baselines)
        WorkspaceAcceptanceStore.shared.set(.changesRequested, for: agent, item: item)
        preview.returnToAgent = true
        preview.notesSheet = nil
    }
}

extension WorkspaceGitPreview {
    var commentMarkers: WorkspaceDiffCommentMarkers {
        var markers = WorkspaceDiffCommentMarkers()
        guard let target = reviewTarget, let file = selected else { return markers }
        for comment in target.notes.comments where !comment.resolved && comment.file.id == file.id && comment.version == target.version {
            for line in comment.excerpt.lines {
                if line.old { markers.old.insert(line.number) } else { markers.new.insert(line.number) }
            }
        }
        return markers
    }

    struct NotesSheet: Identifiable {
        let id = UUID()
        let target: WorkspaceReviewTarget
        var draft: WorkspaceReviewNotes.Comment?
    }

    var commentAction: ((WorkspaceDiffSelection, WorkspaceDiffLayout) -> Void)? {
        guard let target = reviewTarget, let selected, canFind, !busy else { return nil }
        return { [weak self, revision] selection, layout in
            guard let self, !stopped, !loading, !busy, self.revision == revision,
                  self.selected?.id == selected.id, reviewTarget?.version == target.version else { return }
            do {
                guard target.current else { throw GitChangeReadError.indexChanged }
                let excerpt = try selection.reviewExcerpt(in: layout)
                let draft = WorkspaceReviewNotes.Comment(version: target.version, file: selected, excerpt: excerpt)
                notesSheet = NotesSheet(target: target, draft: draft)
            } catch {
                operationError = error
            }
        }
    }
}
