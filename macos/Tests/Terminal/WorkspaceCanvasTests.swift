import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceCanvasTests {
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func browsingRejectsTerminalFocusUntilExplicitEntry() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let controller = TerminalController(app, withBaseConfig: config)
        let window = try #require(controller.window)
        defer { window.close() }
        let original = try #require(controller.surfaceTree.first)
        window.contentView?.addSubview(original)
        window.makeKeyAndOrderFront(nil)
        try #require(window.makeFirstResponder(original))
        controller.focusedSurfaceDidChange(to: original)

        let menu = NSMenu()
        TerminalController.installSidebarMenuItem(in: menu)
        let action = #selector(TerminalController.toggleWorkspaceCanvas(_:))
        let item = try #require(menu.items.first { $0.action == action })
        controller.sidebar.setMode(.light)
        #expect(!controller.validateMenuItem(item))
        controller.sidebar.setMode(.workspace)
        try #require(controller.validateMenuItem(item))
        try #require(NSApp.sendAction(action, to: controller, from: item))
        #expect(window.firstResponder !== original)
        #expect(!window.makeFirstResponder(original))
        controller.sidebar.selectSession(original)
        #expect(window.firstResponder !== original)
        #expect(controller.surfaceTree.first === original)
        try #require(NSApp.sendAction(action, to: controller, from: item))
        #expect(window.firstResponder === original)
    }

    @Test func cameraPreservesPointerAndFitNeverMovesPanes() throws {
        var layout = WorkspaceCanvasLayout()
        let ids = (0..<9).map { _ in UUID() }
        layout.reconcile(ids)
        let frames = layout.frames
        let size = CGSize(width: 840, height: 570)
        layout.fit(in: size)
        let frame = try #require(frames[ids[6]])
        let point = layout.screen(frame, in: size).origin
        layout.zoom(by: 1.73, at: point, in: size)
        let after = layout.screen(frame, in: size).origin
        #expect(abs(after.x - point.x) < 0.001)
        #expect(abs(after.y - point.y) < 0.001)
        #expect(layout.frames == frames)
        layout.fit(in: size)
        #expect(frames.values.allSatisfy { CGRect(origin: .zero, size: size).contains(layout.screen($0, in: size)) })
    }

    @Test func addingClosingAndSnappingLeaveOtherSessionsStationary() throws {
        var layout = WorkspaceCanvasLayout()
        let ids = (0..<4).map { _ in UUID() }
        layout.reconcile(ids)
        let frames = layout.frames
        let moved = layout.move([ids[0], ids[1]], anchor: ids[0], delta: .init(width: 4, height: 80), snap: true)
        #expect(!moved.guides.isEmpty)
        #expect(moved.layout.frames[ids[0]] == frames[ids[0]]?.offsetBy(dx: 0, dy: 80))
        #expect(moved.layout.frames[ids[1]] == frames[ids[1]]?.offsetBy(dx: 0, dy: 80))
        layout = moved.layout
        let incoming = UUID()
        layout.reconcile([ids[0], ids[2], ids[3], incoming])
        #expect(layout.frames[ids[1]] == nil)
        #expect(layout.frames[ids[2]] == frames[ids[2]])
        let inserted = try #require(layout.frames[incoming])
        #expect(!layout.frames.filter { $0.key != incoming }.values.contains(where: inserted.intersects))
        layout = try #require(layout.arrangedInGrid([ids[0], incoming], in: .init(width: 960, height: 600)))
        #expect(layout.frames[ids[3]] == frames[ids[3]])
    }

    @Test func restoresOnlyMaterializedIdentitiesAndGroupNotes() throws {
        let first = UUID(), second = UUID(), closed = UUID(), note = UUID()
        let left = UUID(), right = UUID()
        var layout = WorkspaceCanvasLayout()
        layout.reconcile([first, second, closed, note])
        layout.resized = [second, closed]
        layout.center = .init(x: -702, y: 441)
        layout.scale = 0.63
        let stored = try PropertyListEncoder().encode(layout)
        let decoded = try PropertyListDecoder().decode(WorkspaceCanvasLayout.self, from: stored)
        let restored = decoded.restored(panes: [second: left, first: right], groups: [note])
        #expect(restored.frames.count == 3)
        #expect(restored.frames[left] == layout.frames[second])
        #expect(restored.frames[right] == layout.frames[first])
        #expect(restored.frames[note] == layout.frames[note])
        #expect(restored.resized == [left])
        #expect(restored.center == layout.center)
        #expect(restored.scale == layout.scale)
    }

    @Test func markdownFollowsGroupAcrossRenameAndReload() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory.resolvingSymlinksInPath())
        let id = try catalog.saveGroup(in: project.id, name: "Review")
        let group = try #require(catalog.projects.first?.group(id))
        catalog.setCanvasNote("- [ ] test\n**next**", for: id)
        try catalog.saveGroup(in: project.id, name: "QA", editing: group)
        let other = try catalog.saveGroup(in: project.id, name: "Review")
        let saved = WorkspaceCatalog(defaults: defaults).projects.first
        #expect(saved?.group(id)?.note == "- [ ] test\n**next**")
        #expect(saved?.group(other)?.note == nil)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func entryAfterEditingAndClosureCannotRedirectTyping() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let first = Ghostty.SurfaceView(handle, baseConfig: config)
        let target = Ghostty.SurfaceView(handle, baseConfig: config)
        let tree = try SplitTree(view: first).inserting(view: target, at: first, direction: .right)
        let owner = TerminalController(app, withSurfaceTree: tree)
        let window = try #require(owner.window)
        defer { window.close() }
        let sidebar = owner.sidebar
        sidebar.setMode(.workspace)
        let content = try #require(window.contentView)
        for surface in [first, target] { content.addSubview(surface) }
        window.makeKeyAndOrderFront(nil)
        try #require(window.makeFirstResponder(first))
        owner.focusedSurfaceDidChange(to: first)
        sidebar.openCanvas()
        let canvas = try #require(sidebar.canvas)
        canvas.update(size: .init(width: 800, height: 480))
        let input = WorkspaceCanvasInput.InputView(canvas: canvas)
        content.addSubview(input)
        let editor = NSTextView()
        content.addSubview(editor)
        canvas.editing = UUID()
        try #require(window.makeFirstResponder(editor))
        canvas.editing = nil
        window.makeFirstResponder(nil)
        sidebar.selectSession(target)
        #expect(window.firstResponder !== first && window.firstResponder !== target)
        let view = canvas.layout
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .control],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))
        window.sendEvent(key)
        #expect(window.firstResponder === target)
        #expect(owner.focusedSurface === target)
        #expect(sidebar.canvas == nil)
        #expect(sidebar.savedCanvas == view)
        owner.surfaceTree = .init(view: first)
        await Task.yield()
        #expect(sidebar.canvas != nil)
        #expect(!window.makeFirstResponder(first))
        #expect(window.firstResponder !== first)
    }

    @Test func configuredBindingKeepsPrecedenceOverCanvas() throws {
        let menu = NSMenu()
        TerminalController.installSidebarMenuItem(in: menu)
        let config = try TemporaryConfig("keybind=super+shift+b=new_tab")
        TerminalController.syncSidebarShortcut(config, in: menu)
        let item = try #require(menu.items.first { $0.action == #selector(TerminalController.toggleWorkspaceCanvas(_:)) })
        #expect(item.keyEquivalent.isEmpty)
    }
}
