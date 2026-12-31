import AppKit
import Combine
import Testing
@testable import Ghostty

@MainActor
@Suite(
    // Creating and closing tabs changes the host's key window and undo stack.
    .serialized,
    .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate }
)
struct WorkspaceLayoutTests {
    private func makeSurface(in ghostty: Ghostty.App) throws -> Ghostty.SurfaceView {
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession = WorkspaceSession(projectID: UUID(), groupID: UUID())
        config.workingDirectory = "/dev/null" // Placeholder without a child process.
        return Ghostty.SurfaceView(try #require(ghostty.app), baseConfig: config)
    }

    private func makeTab() throws -> TerminalController {
        let ghostty = try #require(NSApp.delegate as? AppDelegate).ghostty
        let view = try makeSurface(in: ghostty)
        let controller = TerminalController(ghostty, withSurfaceTree: .init(view: view))
        controller.sidebar.applyLayout(mode: .workspace, visible: true, lightTabPosition: nil)
        let window = try #require(controller.window as? TerminalWindow)
        window.tabbingIdentifier = UUID().uuidString
        controller.focusedSurface = view
        return controller
    }

    @Test func confirmingFocusUpdatesRecencyWithoutPublishingTheSameSelection() throws {
        let controller = try makeTab()
        defer { controller.window?.close() }
        let sidebar = controller.sidebar
        let surface = try #require(controller.surfaceTree.first)
        sidebar.recordWorkspaceFocus(surface)
        let earlier = Date(timeIntervalSince1970: 1)
        surface.workspaceSession.lastFocused = earlier
        var updates = 0
        let observation = sidebar.objectWillChange.sink { updates += 1 }
        defer { observation.cancel() }

        sidebar.recordWorkspaceFocus(surface)
        let recorded = try #require(surface.workspaceSession.lastFocused)
        #expect(recorded > earlier)
        #expect(updates == 0)

        sidebar.previousSession = surface
        sidebar.recordWorkspaceFocus(surface)
        #expect(sidebar.previousSession == nil)
        #expect(updates == 1)
    }

    @Test func rejectsStaleTargetsUnrelatedWindowsAndSinglePaneDetachment() throws {
        let current = try makeTab()
        defer { current.window?.close() }
        let other = try makeTab()
        defer { other.window?.close() }
        let target = try #require(current.surfaceTree.first)
        let source = try #require(other.surfaceTree.first)
        let layout = WorkspaceLayout(id: target.id)
        let model = current.sidebar
        #expect(!layout.perform(.move(source.id, .right), in: model))
        #expect(!layout.perform(.move(target.id, .below), in: model))
        #expect(!layout.perform(.detach(target.id), in: model))
        #expect(!layout.perform(.move(UUID(), .right), in: model))
        #expect(current.surfaceTree.first === target)
        #expect(other.surfaceTree.first === source)
    }

    @Test(arguments: [WorkspaceLayout.Position.right, .below])
    func repositionsExistingSplitWithoutLosingIdentityOrMembership(position: WorkspaceLayout.Position) throws {
        let current = try makeTab()
        defer { current.window?.close() }
        let target = try #require(current.surfaceTree.first)
        let source = try makeSurface(in: current.ghostty)
        let session = source.workspaceSession
        current.surfaceTree = try current.surfaceTree.inserting(view: source, at: target, direction: .left)
        let layout = WorkspaceLayout(id: target.id)
        current.focusedSurface = source
        #expect(!layout.perform(.move(source.id, position), in: current.sidebar))
        #expect(current.surfaceTree.first === source)
        current.focusedSurface = target
        #expect(layout.perform(.move(source.id, position), in: current.sidebar))
        guard case .split(let split) = current.surfaceTree.root else {
            Issue.record("Expected two live panes")
            return
        }
        #expect(split.direction == (position == .right ? .horizontal : .vertical))
        #expect(split.left == .leaf(view: target))
        #expect(split.right == .leaf(view: source))
        #expect(source.workspaceSession == session)
        #expect(TerminalController.controller(owning: source) === current)
    }

    @Test func dropIgnoresClosedTabsThatStillReferenceTheMovingSurface() throws {
        let current = try makeTab()
        defer { current.window?.close() }
        let original = try makeTab()
        let source = try #require(original.surfaceTree.first)
        let target = try #require(current.surfaceTree.first)
        let operation = TerminalSplitOperation.drop(.init(payload: source, destination: target, zone: .left))
        original.window?.close()
        current.performSplitAction(operation)
        #expect(!current.surfaceTree.contains(source))

        let live = try makeTab()
        defer { live.window?.close() }
        let sibling = try #require(live.surfaceTree.first)
        live.surfaceTree = try live.surfaceTree.inserting(view: source, at: sibling, direction: .right)
        withExtendedLifetime(original) { current.performSplitAction(operation) }
        #expect(current.surfaceTree.first === source)
        #expect(!live.surfaceTree.contains(source))
        #expect(live.surfaceTree.first === sibling)
    }

    private func changeLightPosition(in controller: TerminalController) -> TerminalTabPosition {
        // Keep the host preference unchanged so a fresh tab would pick the opposite position.
        let sidebar = controller.sidebar
        let position: TerminalTabPosition = sidebar.lightTabPosition == .top ? .left : .top
        sidebar.applyLayout(mode: .workspace, visible: true, lightTabPosition: position)
        return position
    }

    // Model AppKit leaving the incoming window ungrouped without throwing
    // an Objective-C exception across a Swift test frame.
    private final class StandaloneParent: TerminalWindow {
        weak var attemptedChild: NSWindow?
        override var tabGroup: NSWindowTabGroup? { nil }

        override func addTabbedWindow(_ window: NSWindow, ordered: NSWindow.OrderingMode) {
            attemptedChild = window
        }
    }

    @Test func newWorkspaceTabPopulatesItsOwnListIfAppKitLeavesItUngrouped() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let parent = StandaloneParent(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        parent.isReleasedWhenClosed = false
        let current = TerminalController(app, withSurfaceTree: .init())
        current.window = parent
        defer { current.window?.close() }
        current.sidebar.applyLayout(mode: .workspace, visible: true, lightTabPosition: nil)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let child = try #require(TerminalController.newTab(app, from: parent, withBaseConfig: config))
        defer { child.window?.close() }

        let window = try #require(child.window)
        try #require(parent.attemptedChild === window)
        #expect(child.sidebar.mode == .workspace && child.sidebar.isPresented)
        #expect(child.sidebar.tabs.count == 1)
        #expect(child.sidebar.tabs.first === child.sidebar.current)
        #expect(child.sidebar.current.window === window)
    }

    @Test func newProjectTabDoesNotReplayWorkspaceEntrance() throws {
        let current = try makeTab()
        defer { current.window?.close() }
        let projectID = try #require(current.surfaceTree.first?.workspaceSession.projectID)
        let parent = try #require(current.window)
        parent.orderBack(nil)
        let targetWidth: CGFloat = current.sidebar.layoutWidth == 260 ? 220 : 260
        try #require(current.sidebar.resize(to: targetWidth))
        try #require(current.terminalViewContainer).layoutSubtreeIfNeeded()
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null" // Placeholder without a child process.

        // TerminalEntrance seeds its state when windowDidLoad mounts the sidebar.
        // Check the incoming window before that first mount.
        var observedWindow: TerminalWindow?
        let observer = NotificationCenter.default.publisher(for: TerminalWindow.terminalDidAwake)
            .first()
            .sink { notification in
                guard let window = notification.object as? TerminalWindow,
                      let sidebar = window.terminalController?.sidebar else { return }
                observedWindow = window
                #expect(sidebar.mode == .workspace && sidebar.isPresented)
                #expect(sidebar.preferredLayoutWidth == targetWidth)
                #expect(!sidebar.animatesWorkspaceEntrance)
            }
        defer { observer.cancel() }

        let child = try #require(TerminalController.newTab(
            current.ghostty, from: parent, withBaseConfig: config, projectID: projectID
        ))
        defer { child.window?.close() }

        let window = try #require(child.window)
        let group = try #require(parent.tabGroup)
        try #require(group.windows.contains(window))
        #expect(group.selectedWindow === window)
        #expect(observedWindow === window)
        #expect(child.sidebar.isPresented)
        #expect(child.sidebar.layoutWidth == current.sidebar.layoutWidth)
        #expect(!child.sidebar.animatesWorkspaceEntrance)

        child.toggleTerminalSidebar(nil)
        child.toggleTerminalSidebar(nil)
        #expect(child.sidebar.isPresented && child.sidebar.animatesWorkspaceEntrance)
    }

    @Test(arguments: [true, false])
    func newWorkspaceTabInheritsLightPosition(visible: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = try makeTab()
        defer { current.window?.close() }
        let position = changeLightPosition(in: current)
        current.sidebar.loadPreferences(from: defaults)
        // Switching the write destination must not replace the inherited tab layout.
        defaults.set(position == .top ? "left" : "top", forKey: "TerminalLightTabPosition")
        defaults.set(current.sidebar.preferredLayoutWidth + 32, forKey: "TerminalSidebarWidth.workspace")
        if !visible { current.toggleTerminalSidebar(nil) }
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null" // Placeholder without a child process.
        let child = try #require(TerminalController.newTab(current.ghostty, from: current.window, withBaseConfig: config))
        defer { child.window?.close() }
        child.sidebar.loadPreferences(from: defaults)
        #expect(child.sidebar.mode == .workspace)
        #expect(child.sidebar.isVisible == visible)
        #expect(child.sidebar.lightTabPosition == position)
        #expect(child.sidebar.preferredLayoutWidth == current.sidebar.preferredLayoutWidth)
        child.showLightSidebar(nil)
        #expect(defaults.string(forKey: "TerminalSidebarMode") == TerminalSidebarMode.light.rawValue)
        #expect(child.sidebar.isVisible == (position == .left))
        #expect(current.sidebar.lightTabPosition == position)
        #expect(current.sidebar.mode == .light)
    }

    @Test func detachTransfersOnlyTheSelectedViewIntoTheSameWindowGroup() throws {
        let current = try makeTab()
        defer { current.window?.close() }
        let position = changeLightPosition(in: current)
        let target = try #require(current.surfaceTree.first)
        let source = try makeSurface(in: current.ghostty)
        source.workspaceSession.order = 3
        let previousFocus = Date(timeIntervalSince1970: 1)
        source.workspaceSession.lastFocused = previousFocus
        let session = source.workspaceSession
        current.surfaceTree = try current.surfaceTree.inserting(view: source, at: target, direction: .right)
        let layout = WorkspaceLayout(id: target.id)
        try #require(layout.perform(.detach(source.id), in: current.sidebar))
        let detached = try #require(TerminalController.controller(owning: source) as? TerminalController)
        defer { detached.window?.close() }
        #expect(detached !== current)
        #expect(current.surfaceTree.first === target)
        #expect(!current.surfaceTree.contains(source))
        #expect(detached.surfaceTree.first === source)
        #expect(detached.sidebar.mode == .workspace)
        #expect(detached.sidebar.lightTabPosition == position)
        #expect(current.window?.tabGroup?.windows.contains { $0 === detached.window } == true)
        // AppKit may make the detached tab key synchronously, advancing lastFocused.
        #expect(source.workspaceSession.projectID == session.projectID)
        #expect(source.workspaceSession.groupID == session.groupID)
        #expect(source.workspaceSession.order == session.order)
        let lastFocused = try #require(source.workspaceSession.lastFocused)
        #expect(lastFocused >= previousFocus)
    }
}
