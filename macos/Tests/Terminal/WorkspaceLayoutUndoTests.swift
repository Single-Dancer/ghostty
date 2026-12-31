import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceLayoutUndoTests {
    private typealias Surface = Ghostty.SurfaceView

    private func withTabs(_ test: (TerminalController, Surface, Surface, Surface, ExpiringUndoManager) throws -> Void) throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let savedManager = delegate.undoManager
        let manager = ExpiringUndoManager()
        manager.groupsByEvent = false
        delegate.undoManager = manager
        defer {
            manager.removeAllActions(withTarget: delegate.ghostty)
            delegate.undoManager = savedManager
        }

        let ghostty = delegate.ghostty
        let handle = try #require(ghostty.app)
        func surface() -> Surface {
            var config = Ghostty.SurfaceConfiguration()
            config.workspaceSession.projectID = UUID()
            config.workingDirectory = "/dev/null" // Keep the test free of child processes.
            return Surface(handle, baseConfig: config)
        }
        let target = surface()
        let moving = surface()
        let sibling = surface()
        let home = TerminalController(ghostty, withSurfaceTree: .init(view: target))
        let window = try #require(home.window)
        let identifier = UUID().uuidString
        window.tabbingIdentifier = identifier
        home.sidebar.setMode(.workspace)
        home.focusedSurfaceDidChange(to: target)
        defer {
            for controller in TerminalController.all where controller.surfaceTree.contains(where: {
                $0 === target || $0 === moving || $0 === sibling
            }) {
                controller.window?.close()
            }
        }
        try test(home, target, moving, sibling, manager)
    }

    private func join(_ moving: Surface, _ sibling: Surface, to home: TerminalController) throws -> TerminalController {
        let tree = try SplitTree(view: moving).inserting(view: sibling, at: moving, direction: .right)
        let other = TerminalController(home.ghostty, withSurfaceTree: tree)
        let parent = try #require(home.window)
        let child = try #require(other.window)
        child.tabbingIdentifier = parent.tabbingIdentifier
        other.sidebar.setMode(.workspace)
        other.focusedSurfaceDidChange(to: moving)
        try #require(parent.addTabbedWindowSafely(child, ordered: .above))
        parent.tabGroup?.selectedWindow = parent
        return other
    }

    private func group(_ manager: ExpiringUndoManager, _ apply: () throws -> Void) rethrows {
        manager.beginUndoGrouping()
        defer { manager.endUndoGrouping() }
        try apply()
    }

    private func owners(_ surface: Surface) -> [TerminalController] {
        TerminalController.all.filter { $0.window?.contentView != nil && $0.surfaceTree.contains(surface) }
    }

    @Test func undoAfterEmptyingSourceInTwoStepsRestoresBothPanes() throws {
        try withTabs { home, target, moving, sibling, manager in
            let original = try join(moving, sibling, to: home)
            let originalTree = original.surfaceTree
            try group(manager) {
                try #require(WorkspaceLayout(id: target.id).perform(.move(moving.id, .right), in: home.sidebar))
            }
            let focus = try #require(home.focusedSurface)
            try group(manager) {
                try #require(WorkspaceLayout(id: focus.id).perform(.move(sibling.id, .below), in: home.sidebar))
            }
            manager.undo()
            manager.undo()
            let restored = try #require(owners(sibling).first)
            #expect(restored !== original)
            #expect(restored.surfaceTree.root == originalTree.root)
            #expect(owners(moving) == [restored])
            #expect(home.surfaceTree.root == .leaf(view: target))
            manager.redo()
            manager.redo()
            #expect(owners(moving) == [home])
            #expect(owners(sibling) == [home])
        }
    }

    @Test func nativeDropThenEmptySourceIntoSiblingTabPreservesBothOwners() throws {
        try withTabs { home, target, moving, sibling, manager in
            let original = try join(moving, sibling, to: home)
            var config = Ghostty.SurfaceConfiguration()
            config.workspaceSession.projectID = UUID()
            config.workingDirectory = "/dev/null"
            let external = Surface(try #require(home.ghostty.app), baseConfig: config)
            let other = TerminalController(home.ghostty, withSurfaceTree: .init(view: external))
            let window = try #require(other.window)
            defer { window.close() }
            window.tabbingIdentifier = UUID().uuidString
            group(manager) {
                other.performSplitAction(.drop(.init(payload: moving, destination: external, zone: .right)))
            }
            #expect(owners(moving) == [other])
            home.window?.tabGroup?.selectedWindow = home.window
            try group(manager) {
                try #require(WorkspaceLayout(id: target.id).perform(.move(sibling.id, .right), in: home.sidebar))
            }
            manager.undo()
            manager.undo()
            let restored = try #require(owners(sibling).first)
            #expect(restored !== original)
            #expect(owners(moving) == [restored])
            #expect(other.surfaceTree.root == .leaf(view: external))
            manager.redo()
            manager.redo()
            #expect(owners(moving) == [other])
            #expect(owners(sibling) == [home])
        }
    }

    @Test func undoDoesNotOverwriteAReopenedLittleTerminal() throws {
        try withTabs { home, target, moving, sibling, manager in
            let little = LittleTerminalController(home.ghostty)
            little.surfaceTree = .init(view: moving)
            _ = try #require(little.window)
            defer { little.window?.close() }
            little.bindFocusedSurface(moving)
            group(manager) {
                home.performSplitAction(.drop(.init(payload: moving, destination: target, zone: .right)))
            }
            try #require(little.surfaceTree.isEmpty && home.surfaceTree.contains(moving))
            #expect(little.focusedSurface == nil)
            little.surfaceTree = .init(view: sibling)
            manager.undo()
            #expect(little.surfaceTree.first === sibling)
            #expect(owners(moving) == [home])
        }
    }

    @Test func detachAndReattachRoundTripNeverDuplicatesPane() throws {
        try withTabs { home, target, moving, _, manager in
            home.surfaceTree = try home.surfaceTree.inserting(view: moving, at: target, direction: .right)
            let layout = WorkspaceLayout(id: target.id)
            try group(manager) { try #require(layout.perform(.detach(moving.id), in: home.sidebar)) }
            home.window?.tabGroup?.selectedWindow = home.window
            try group(manager) { try #require(layout.perform(.move(moving.id, .right), in: home.sidebar)) }
            manager.undo()
            manager.undo()
            #expect(owners(moving) == [home])
            manager.redo()
            manager.redo()
            #expect(owners(moving) == [home])
            #expect(home.surfaceTree.isSplit)
        }
    }

    @Test func redoClosesTheRecreatedDetachedTab() throws {
        try withTabs { home, target, moving, _, manager in
            home.surfaceTree = try home.surfaceTree.inserting(view: moving, at: target, direction: .right)
            try group(manager) {
                try #require(WorkspaceLayout(id: target.id).perform(.detach(moving.id), in: home.sidebar))
            }
            let detached = try #require(owners(moving).first)
            group(manager) { detached.closeTabImmediately() }
            #expect(owners(moving).isEmpty)
            manager.undo()
            manager.undo()
            #expect(owners(moving) == [home])
            manager.redo()
            let recreated = try #require(owners(moving).first)
            #expect(recreated !== detached)
            #expect(recreated !== home)
            try #require(manager.canRedo)
            manager.redo()
            #expect(owners(moving).isEmpty)
            #expect(owners(target) == [home])
            #expect(home.surfaceTree.root == .leaf(view: target))
        }
    }

    @Test(arguments: [true, false])
    func undoAfterClosingAndRestoringEitherTab(closeSource: Bool) throws {
        try withTabs { home, target, moving, sibling, manager in
            let other = try join(moving, sibling, to: home)
            try group(manager) {
                try #require(WorkspaceLayout(id: target.id).perform(.move(moving.id, .right), in: home.sidebar))
            }
            group(manager) { (closeSource ? other : home).closeTabImmediately() }
            manager.undo()
            manager.undo()
            let restored = try #require(owners(sibling).first)
            #expect(owners(moving) == [restored])
            #expect(owners(target).first?.surfaceTree.isSplit == false)
        }
    }

    @Test func staleOwnerDoesNotRemovePaneFromOtherSide() throws {
        try withTabs { home, target, moving, sibling, manager in
            let source = try join(moving, sibling, to: home)
            try group(manager) {
                try #require(WorkspaceLayout(id: target.id).perform(.move(moving.id, .right), in: home.sidebar))
            }
            source.window?.close()
            manager.undo()
            #expect(owners(moving) == [home])
            #expect(home.surfaceTree.contains(target))
        }
    }

    @Test func backgroundDetachRestoresBothFocusAndZoom() throws {
        try withTabs { home, target, moving, sibling, manager in
            let other = try join(moving, sibling, to: home)
            other.surfaceTree = .init(root: other.surfaceTree.root, zoomed: .leaf(view: moving))
            try group(manager) {
                try #require(WorkspaceLayout(id: target.id).perform(.detach(moving.id), in: home.sidebar))
            }
            #expect(other.focusedSurface === sibling)
            sibling.titleOverride = "remaining"
            sibling.pwd = "/tmp/remaining"
            moving.titleOverride = "moved"
            moving.pwd = "/tmp/moved"
            #expect(other.sidebar.current.title == "remaining")
            #expect(other.sidebar.current.directory == "remaining")
            manager.undo()
            #expect(home.window?.tabGroup?.selectedWindow === home.window)
            #expect(home.focusedSurface === target)
            #expect(other.focusedSurface === moving)
            #expect(other.sidebar.current.title == "moved")
            #expect(other.sidebar.current.directory == "moved")
            #expect(other.surfaceTree.zoomed == .leaf(view: moving))
        }
    }
}
