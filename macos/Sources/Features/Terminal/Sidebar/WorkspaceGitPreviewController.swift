import SwiftUI

extension TerminalController {
    var canShowGitChanges: Bool {
        sidebar.mode == .workspace && canShowSessionSwitcher && !sidebar.showsDisplayOptions &&
            sidebar.current.location?.directory != nil && sidebar.current.location?.id == focusedSurface?.id
    }

    @IBAction func showGitChanges(_ sender: Any?) {
        openGitPreview()
    }

    func openGitPreview(at expected: WorkspaceSessionLocation? = nil, root: URL? = nil, showWorktrees: Bool = false) {
        guard canShowGitChanges, let location = sidebar.current.location, let path = location.directory,
              expected == nil || expected == location else { return }
        let preview = WorkspaceGitPreview(source: location.id, directory: URL(fileURLWithPath: path), root: root)
        preview.openWorktreesAfterRefresh = showWorktrees
        presentGitPreview(preview)
    }

    func openGitCommitPreview(sha: String, in repoRoot: URL, for source: Ghostty.SurfaceView) {
        guard window?.attachedSheet == nil, !commandPaletteIsShowing,
              surfaceTree.contains(source), GitRevisionComparison.isCommitID(sha) else { return }
        if sidebar.gitPreview != nil { closeGitPreview(restoreFocus: false) }
        presentGitPreview(WorkspaceGitPreview(
            source: source.id,
            directory: repoRoot,
            root: repoRoot,
            comparison: .commit(sha)
        ))
    }

    // The overview refers to the checkout where the agent started, even if
    // the terminal now reports a different current directory.
    func openAgentReview(_ request: WorkspaceReviewRequest, source: Ghostty.SurfaceView) {
        guard sidebar.mode == .workspace, canShowSessionSwitcher,
              let window, window.firstResponder === source, surfaceTree.contains(source) else { return }
        let base = request.base
        guard (try? WorkspaceCheckoutIdentity(base.root)) == base.identity else {
            LocalizedAlert(message: WorkspaceGitError.invalidWorktree.localizedDescription)
                .beginSheetModal(for: window)
            return
        }
        let preview = WorkspaceGitPreview(
            source: source.id, directory: base.root, root: base.root, comparison: request.comparison, identity: base.identity
        )
        preview.openNotesAfterRefresh = request.showComments
        presentGitPreview(preview, base: base)
    }

    private func presentGitPreview(_ review: WorkspaceGitPreview, base: WorkspaceReviewBase? = nil) {
        guard let container = terminalViewContainer else { return }
        if let surface = surfaceTree.first(where: { $0.id == review.source }), let agent = surface.workspaceAgent {
            review.reviewOrigin = .init(surface: surface, agent: agent, base: base)
        }
        sidebar.closeCanvas(restoreFocus: false)
        sidebar.gitPreview = review
        let host = GitPreviewHost(rootView: WorkspaceGitPreviewView(review: review, sidebar: sidebar))
        host.sizingOptions = []
        container.showGitPreview(host)
        review.refresh()
    }

    func closeGitPreview(restoreFocus: Bool = true) {
        guard let preview = sidebar.gitPreview else { return }
        preview.stop()
        terminalViewContainer?.showGitPreview(nil)
        sidebar.gitPreview = nil
        guard restoreFocus, let target = surfaceTree.first(where: { $0.id == preview.source }),
              target.window === window else { return }
        window?.makeFirstResponder(target)
        target.markWorkspaceReplyReadIfVisible()
    }

    func handlePreviewShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let review = sidebar.gitPreview, terminalViewContainer?.focusedGitPreviewHost != nil,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command else { return false }
        if event.keyCode == Ghostty.Input.Key.enter.keyCode, review.focus == .commit {
            guard (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            if !event.isARepeat { review.commit() }
            return true
        }
        let shortcut = event.charactersIgnoringModifiers?.lowercased()
        switch shortcut {
        case "[", "]":
            guard review.operations != nil, (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            if !event.isARepeat { review.selectSection(shortcut == "[" ? .changes : .history) }
        case "f":
            if review.canFind {
                review.showDetail = true
                review.search = review.search ?? ""
                review.focus = .search
            }
        case "r": if !event.isARepeat { review.refresh() }
        case "w": closeGitPreview()
        default: return false
        }
        return true
    }

    func handlePreviewKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let review = sidebar.gitPreview, terminalViewContainer?.focusedGitPreviewHost != nil,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        if review.showingHistory {
            return handleHistoryKey(event, review: review)
        }
        if review.focus == .commit {
            // AppKit normally submits a field on Return and selects the draft.
            // Reserve submission for Command-Return so the body stays editable.
            if event.keyCode == Ghostty.Input.Key.enter.keyCode, let editor = window?.firstResponder as? NSTextView {
                editor.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            let forwardTab = event.keyCode == Ghostty.Input.Key.tab.keyCode && !event.modifierFlags.contains(.shift)
            guard forwardTab || event.keyCode == Ghostty.Input.Key.escape.keyCode else { return false }
            review.showFileList()
            return true
        }
        let reading = window?.firstResponder is WorkspaceDiffDocument
        switch event.keyCode {
        case Ghostty.Input.Key.escape.keyCode:
            if review.search != nil {
                review.search = nil
                review.focus = .code
            } else if !review.filter.isEmpty && !reading {
                review.filter = ""
            } else if review.comparison != nil {
                review.showWorktree()
            } else {
                closeGitPreview()
            }
        case Ghostty.Input.Key.tab.keyCode:
            if event.modifierFlags.contains(.shift), !reading, review.focus == .files, review.showsCommitPanel, !review.busy {
                review.showFileList()
                review.focus = .commit
            } else if !reading, review.focus == .files, !review.canFind, !review.showDetail, !review.hideFiles, review.operations != nil {
                // With no diff to focus, let AppKit advance through the preview controls.
                return false
            } else if reading || !review.canFind {
                review.showFileList()
            } else {
                review.showDetail = true
                review.focus = .code
                review.navigation.focus()
            }
        case Ghostty.Input.Key.arrowUp.keyCode, Ghostty.Input.Key.arrowDown.keyCode:
            guard !reading, review.focus != .search else { return false }
            review.move(event.keyCode == Ghostty.Input.Key.arrowUp.keyCode ? -1 : 1)
        case Ghostty.Input.Key.enter.keyCode:
            guard !reading, review.focus != .search else { return false }
            if review.selected == nil { review.move(1) }
            guard review.selected != nil else { return true }
            review.showDetail = true
            review.focus = .code
            review.navigation.focus()
        default: return false
        }
        return true
    }

    private func handleHistoryKey(_ event: NSEvent, review: WorkspaceGitPreview) -> Bool {
        let history = review.history
        if event.keyCode == Ghostty.Input.Key.escape.keyCode {
            if history.comparing {
                history.comparing = false
            } else {
                closeGitPreview()
            }
            return true
        }
        // SHA fields need their own Return, Tab and cursor keys.
        guard (window?.firstResponder as? NSTextView)?.isFieldEditor != true,
              review.operations != nil else { return false }
        switch event.keyCode {
        case Ghostty.Input.Key.arrowUp.keyCode: history.move(-1)
        case Ghostty.Input.Key.arrowDown.keyCode: history.move(1)
        case Ghostty.Input.Key.enter.keyCode:
            if history.selection == nil { history.move(1) }
            if let id = history.selection, !event.isARepeat { review.showComparison(.commit(id)) }
        default: return false
        }
        return true
    }
}

extension TerminalSidebarModel {
    // A delayed document load must not take the shared field editor away
    // from a native tab title that the user has started editing meanwhile.
    var gitPreviewWantsCodeFocus: Bool {
        gitPreview?.focus == .code && current.window?.terminalController?.terminalViewContainer?.focusedGitPreviewHost != nil
    }
}

extension WorkspaceGitPreview {
    func showFileList() {
        search = nil
        showDetail = false
        hideFiles = false
        focus = .files
    }
}

private final class GitPreviewHost: NSHostingView<WorkspaceGitPreviewView> {
    override var acceptsFirstResponder: Bool { true }
}
