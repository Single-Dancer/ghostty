import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await MainActor.run { NSApp?.delegate is AppDelegate } })
struct WorkspaceGitPreviewInputTests {
    private func makeWindow(
        tree: SplitTree<Ghostty.SurfaceView>? = nil
    ) throws -> (TerminalController, TerminalWindow) {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = TerminalController(app, withSurfaceTree: tree ?? .init())
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 768, height: 480),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = TerminalViewContainer { EmptyView() }
        controller.window = window
        controller.sidebar.current.window = window
        return (controller, window)
    }

    private func key(
        _ code: UInt16, _ text: String, in window: NSWindow,
        type: NSEvent.EventType = .keyDown, command: Bool = false, repeating: Bool = false
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: command ? .command : [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: repeating, keyCode: code
        ))
    }

    private func placeholderSurface() throws -> Ghostty.SurfaceView {
        let handle = try #require((NSApp.delegate as? AppDelegate)?.ghostty.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null" // Placeholder surfaces start no shell.
        let surface = Ghostty.SurfaceView(handle, baseConfig: config)
        try #require(surface.surface == nil)
        return surface
    }

    @Test func explicitSelectionDismissesOnlyAnOwnedTabsPreview() async throws {
        let first = try placeholderSurface()
        let second = try placeholderSurface()
        let tree = try SplitTree(view: first).inserting(view: second, at: first, direction: .right)
        let (destination, window) = try makeWindow(tree: tree)
        let (source, other) = try makeWindow()
        defer { other.close(); window.close() }
        window.contentView?.addSubview(first)
        window.contentView?.addSubview(second)
        let preview = WorkspaceGitPreview(source: first.id, directory: FileManager.default.temporaryDirectory)
        destination.sidebar.gitPreview = preview
        destination.terminalViewContainer?.showGitPreview(KeyReceiver())
        source.sidebar.selectSession(second)
        #expect(destination.sidebar.gitPreview === preview)
        #expect(!window.makeFirstResponder(first))

        window.tabbingIdentifier = UUID().uuidString
        other.tabbingIdentifier = window.tabbingIdentifier
        try #require(window.addTabbedWindowSafely(other, ordered: .above))
        window.tabGroup?.selectedWindow = other
        source.sidebar.selectSession(second)
        #expect(destination.sidebar.gitPreview == nil)
        for _ in 0..<100 where destination.workspaceFocus.isSelecting {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(window.firstResponder === second)
    }

    @Test func sharedFieldEditorOnlyRoutesPreviewControlsToThePreview() throws {
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let host = KeyReceiver()
        let preview = WorkspaceGitPreview(source: UUID(), directory: FileManager.default.temporaryDirectory)
        controller.sidebar.gitPreview = preview
        controller.terminalViewContainer?.showGitPreview(host)
        let filter = NSTextField(frame: NSRect(x: 10, y: 10, width: 150, height: 24))
        let title = NSTextField(frame: filter.frame)
        host.addSubview(filter)
        window.contentView?.addSubview(title)
        try #require(window.makeFirstResponder(filter))
        let editor = try #require(window.firstResponder as? NSTextView)
        let escape = try key(53, "\u{1b}", in: window)
        preview.filter = "files"
        #expect(controller.handlePreviewKey(escape))
        #expect(preview.filter.isEmpty)

        try #require(window.makeFirstResponder(title))
        try #require(window.firstResponder === editor)
        preview.focus = .code
        #expect(!controller.sidebar.gitPreviewWantsCodeFocus)
        let enter = try key(36, "\r", in: window)
        let close = try key(13, "w", in: window, command: true)
        #expect(!controller.handlePreviewKey(enter))
        #expect(!controller.handlePreviewKey(escape))
        #expect(!controller.handlePreviewShortcut(close))
        #expect(controller.sidebar.gitPreview === preview)
        window.tabTitleEditor(window.tabTitleEditor, didFinishEditing: window)
        #expect(window.firstResponder === host)
        #expect(controller.sidebar.gitPreviewWantsCodeFocus)
        // AppKit may leave focus on the window between two document views.
        try #require(window.makeFirstResponder(nil))
        #expect(controller.sidebar.gitPreviewWantsCodeFocus)
        #expect(controller.terminalViewContainer?.focusedGitPreviewHost === host)
        try #require(window.makeFirstResponder(filter))
        filter.removeFromSuperview()
        #expect(window.firstResponder === host)
        #expect(controller.handlePreviewKey(escape))
        #expect(controller.sidebar.gitPreview == nil)
    }

    @Test func previewIncludesTheCoveredSurfaceInModifierTracking() throws {
        let surface = try placeholderSurface()
        let (controller, window) = try makeWindow(tree: .init(view: surface))
        defer { window.close() }
        controller.focusedSurface = surface
        #expect(controller.modifierEventTargets(isMainWindow: true).isEmpty)
        #expect(controller.modifierEventTargets(isMainWindow: false).first === surface)
        controller.sidebar.gitPreview = WorkspaceGitPreview(source: surface.id, directory: FileManager.default.temporaryDirectory)
        controller.terminalViewContainer?.showGitPreview(KeyReceiver())
        #expect(controller.modifierEventTargets(isMainWindow: true).first === surface)
        controller.closeGitPreview(restoreFocus: false)
        #expect(controller.modifierEventTargets(isMainWindow: true).isEmpty)
    }

    @Test(arguments: [true, false])
    func closingShortcutConsumesRepeatsAndReleaseEvenAfterFocusChanges(commandHeld: Bool) throws {
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let input = KeyReceiver()
        window.contentView?.addSubview(input)
        controller.sidebar.gitPreview = WorkspaceGitPreview(source: UUID(), directory: FileManager.default.temporaryDirectory)
        controller.terminalViewContainer?.showGitPreview(KeyReceiver())
        // The physical code may differ from the US layout's W key.
        let close = try key(14, "w", in: window, command: true)
        try #require(window.performKeyEquivalent(with: close))
        try #require(controller.sidebar.gitPreview == nil)
        try #require(window.makeFirstResponder(input))
        let held = try key(14, "w", in: window, command: true, repeating: true)
        #expect(window.performKeyEquivalent(with: held))
        window.sendEvent(try key(14, "e", in: window, repeating: true))
        let release = try key(14, "e", in: window, type: .keyUp, command: commandHeld)
        if commandHeld {
            // Install a real SurfaceView local monitor for Command-modified releases.
            window.contentView?.addSubview(try placeholderSurface())
            NSApp.sendEvent(release)
        } else {
            window.sendEvent(release)
        }
        #expect(input.received.isEmpty)
        #expect(!window.consumeShortcutKeyContinuation(release))
    }

    @Test func losingTheCloseKeyReleaseDoesNotSwallowAFreshPress() throws {
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let input = KeyReceiver()
        window.contentView?.addSubview(input)
        controller.sidebar.gitPreview = WorkspaceGitPreview(source: UUID(), directory: FileManager.default.temporaryDirectory)
        controller.terminalViewContainer?.showGitPreview(KeyReceiver())
        let close = try key(13, "w", in: window, command: true)
        try #require(window.performKeyEquivalent(with: close))
        try #require(window.makeFirstResponder(input))
        window.sendEvent(try key(13, "w", in: window))
        window.sendEvent(try key(13, "w", in: window, repeating: true))
        window.sendEvent(try key(13, "w", in: window, type: .keyUp))
        #expect(input.received == [.keyDown, .keyDown, .keyUp])
    }

    @Test(arguments: [true, false])
    func fileNavigationFollowsFocusWhenLeavingCodeSearch(compact: Bool) async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.write("one", "one")
        try repo.write("two", "two")
        try repo.git("add", ".")
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let preview = WorkspaceGitPreview(source: UUID(), directory: repo.root)
        defer { preview.stop() }
        controller.sidebar.gitPreview = preview
        controller.terminalViewContainer?.showGitPreview(KeyReceiver())
        preview.refresh()
        for _ in 0..<200 where !preview.canFind { try await Task.sleep(for: .milliseconds(25)) }
        try #require(preview.canFind)
        let find = try key(3, "f", in: window, command: true)
        let down = try key(125, "\u{f701}", in: window)
        let enter = try key(36, "\r", in: window)
        try #require(controller.handlePreviewShortcut(find))
        #expect(!controller.handlePreviewKey(down))
        #expect(!controller.handlePreviewKey(enter))
        if compact {
            preview.showFileList()
            #expect(preview.search == nil && !preview.showDetail)
        } else {
            preview.focus = .files
            #expect(preview.search != nil)
        }
        #expect(controller.handlePreviewKey(down))
        #expect(preview.selected?.path == "two")
        #expect(controller.handlePreviewKey(enter))
        #expect(preview.showDetail && preview.focus == .code)
    }

    @Test(arguments: [true, false])
    func tabMovesBetweenFilterAndCommitDraftWithoutSubmitting(staged: Bool) async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.write("one", "one")
        if staged { try repo.git("add", ".") }
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let preview = WorkspaceGitPreview(source: UUID(), directory: repo.root)
        defer { preview.stop() }
        controller.sidebar.gitPreview = preview
        controller.terminalViewContainer?.showGitPreview(KeyReceiver())
        let backTab = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{19}", charactersIgnoringModifiers: "\t",
            isARepeat: false, keyCode: 48
        ))
        #expect(controller.handlePreviewKey(backTab))
        #expect(preview.focus == .files)
        preview.refresh()
        for _ in 0..<200 where preview.loading || (staged && !preview.canFind) {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(preview.showsCommitPanel && preview.canFind == staged)
        let tab = try key(48, "\t", in: window)
        #expect(controller.handlePreviewKey(tab) == staged)
        #expect(preview.focus == (staged ? .code : .files))
        if staged { preview.showFileList() }
        #expect(controller.handlePreviewKey(backTab))
        #expect(preview.focus == .commit)
        preview.commitMessage = "draft"
        #expect(!controller.handlePreviewKey(backTab))
        #expect(preview.focus == .commit)
        #expect(controller.handlePreviewKey(tab))
        #expect(preview.focus == .files && preview.commitMessage == "draft" && !preview.busy)
    }

    @Test func sectionShortcutsPreserveTheDraftAndRespectComposition() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.write("one", "one")
        try repo.git("add", ".")
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let host = KeyReceiver()
        let preview = WorkspaceGitPreview(source: UUID(), directory: repo.root)
        defer { preview.stop() }
        controller.sidebar.gitPreview = preview
        controller.terminalViewContainer?.showGitPreview(host)
        preview.refresh()
        for _ in 0..<200 where preview.loading { try await Task.sleep(for: .milliseconds(25)) }
        let editor = NSTextView(frame: host.bounds)
        host.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        preview.focus = .commit
        preview.commitMessage = "draft"
        try #require(preview.canCommit)
        let changes = try key(33, "[", in: window, command: true)
        let history = try key(30, "]", in: window, command: true)
        let plain = try key(30, "]", in: window)
        let held = try key(30, "]", in: window, command: true, repeating: true)
        #expect(!controller.handlePreviewShortcut(plain))
        #expect(controller.handlePreviewShortcut(held))
        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(editor.hasMarkedText())
        #expect(!controller.handlePreviewShortcut(history))
        #expect(!preview.showingHistory && preview.focus == .commit)
        editor.unmarkText()
        #expect(window.performKeyEquivalent(with: history))
        #expect(preview.showingHistory && preview.focus == .files && !preview.canCommit)
        #expect(window.performKeyEquivalent(with: changes))
        #expect(!preview.showingHistory && preview.focus == .files && preview.canCommit)
        #expect(preview.commitMessage == "draft" && !preview.busy)
    }

    @Test func historyKeysOpenTheSelectedCommitAndLeaveSHAFieldsAlone() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "first")
        try repo.git("commit", "--allow-empty", "-m", "second")
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let host = KeyReceiver()
        let preview = WorkspaceGitPreview(source: UUID(), directory: repo.root)
        defer { preview.stop() }
        controller.sidebar.gitPreview = preview
        controller.terminalViewContainer?.showGitPreview(host)
        preview.refresh()
        func wait() async throws {
            for _ in 0..<200 where preview.loading || preview.history.loading {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(!preview.loading && preview.failure == nil && preview.history.error == nil)
        }
        try await wait()
        try #require(preview.showingHistory && preview.history.graph.rows.count == 2)
        let down = try key(125, "\u{f701}", in: window)
        let enter = try key(36, "\r", in: window)
        let escape = try key(53, "\u{1b}", in: window)
        #expect(controller.handlePreviewKey(down))
        #expect(controller.handlePreviewKey(down))
        let first = try #require(preview.history.graph.rows.last?.id)
        #expect(preview.history.selection == first)
        #expect(controller.handlePreviewKey(enter))
        try await wait()
        #expect(preview.comparison == .commit(first) && !preview.showingHistory)
        let changes = try key(33, "[", in: window, command: true)
        #expect(!controller.handlePreviewShortcut(changes))
        #expect(preview.comparison == .commit(first) && preview.section == .history)
        #expect(controller.handlePreviewKey(escape))
        try await wait()
        #expect(preview.showingHistory && preview.history.selection == first)
        preview.history.comparing = true
        let field = NSTextField(frame: host.bounds)
        host.addSubview(field)
        try #require(window.makeFirstResponder(field))
        #expect(!controller.handlePreviewKey(enter))
        #expect(!controller.handlePreviewKey(down))
        #expect(controller.handlePreviewKey(escape))
        #expect(!preview.history.comparing && controller.sidebar.gitPreview === preview)
    }

    @Test func commitFieldKeepsEditingKeysAndEscapeReturnsToFiles() throws {
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let preview = WorkspaceGitPreview(source: UUID(), directory: FileManager.default.temporaryDirectory)
        controller.sidebar.gitPreview = preview
        let host = KeyReceiver()
        controller.terminalViewContainer?.showGitPreview(host)
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 180, height: 60))
        field.stringValue = "draft"
        host.addSubview(field)
        try #require(window.makeFirstResponder(field))
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        preview.focus = .commit
        preview.commitMessage = "draft"
        let enter = try key(36, "\r", in: window)
        let down = try key(125, "\u{f701}", in: window)
        let escape = try key(53, "\u{1b}", in: window)
        #expect(controller.handlePreviewKey(enter))
        #expect(editor.string == "draft\n")
        #expect(!controller.handlePreviewKey(down))
        #expect(controller.handlePreviewKey(escape))
        #expect(preview.focus == .files && preview.commitMessage == "draft")
        #expect(controller.sidebar.gitPreview === preview)
    }

    private final class KeyReceiver: NSView {
        override var acceptsFirstResponder: Bool { true }
        var received: [NSEvent.EventType] = []
        override func keyDown(with event: NSEvent) { received.append(event.type) }
        override func keyUp(with event: NSEvent) { received.append(event.type) }
    }
}
