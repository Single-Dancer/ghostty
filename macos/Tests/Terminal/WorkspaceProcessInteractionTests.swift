import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceProcessInteractionTests {
    private func processRows(project: WorkspaceProject? = nil) -> [WorkspaceServiceRow] {
        let shell = WorkspaceProcessID(pid: 200, seconds: 100, microseconds: 0)
        let root = WorkspaceProcessIndex.Root(id: shell, instance: UUID())
        let origin = WorkspaceProcessOrigin(root: root, kind: .workspace, title: "Shell", projectID: project?.id)
        var sample = WorkspaceServiceSnapshot()
        for (index, name) in ["zsh", "codex", "worker", "sibling"].enumerated() {
            let id = WorkspaceProcessID(pid: shell.pid + pid_t(index), seconds: 100 + UInt64(index), microseconds: 0)
            sample.origins[id] = root
            sample.processes[id] = .init(
                id: id, group: shell.pid, tty: 34, foreground: shell.pid, ancestors: [shell.pid],
                name: name, directory: nil, memory: nil, cpu: nil, parent: index == 3 ? shell.pid : id.pid - 1
            )
        }
        return sample.processRows(origins: [root: origin], projects: project.map { [$0] } ?? [])
    }

    @Test func unavailableDirectoryDoesNotImplyProjectRoot() throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let worker = try #require(processRows(project: fixture.project).first { $0.name == "worker" })
        #expect(worker.project?.id == fixture.project.id)
        #expect(worker.directory == nil)
    }

    private struct FilteredTree: View {
        let rows: [WorkspaceServiceRow]
        @ObservedObject var page: WorkspaceServicePage

        var body: some View {
            let matches = rows.filter { page.includes($0, hidden: false) }
            VStack(spacing: 0) {
                if !matches.isEmpty { WorkspaceProcessTree(rows: matches, page: page) }
            }.frame(width: 390)
        }
    }

    @Test func noResultsThenClearPreservesCollapsedBranch() throws {
        let page = WorkspaceServicePage()
        page.source = .processes
        let rows = processRows()
        let host = NSHostingView(rootView: FilteredTree(rows: rows, page: page))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        let initial = host.fittingSize.height
        try probe.send(.leftMouseDown, x: 26, y: 88)
        try probe.send(.leftMouseUp, x: 26, y: 88)
        try probe.wait("Collapse Codex") { host.fittingSize.height < initial }
        let collapsed = host.fittingSize.height
        page.search = "no such process"
        try probe.wait("The tree is removed for an empty search result") { host.fittingSize.height == 0 }
        page.search = ""
        try probe.wait("Restore the tree") { host.fittingSize.height > 0 }
        #expect(host.fittingSize.height == collapsed)
    }

    @Test(arguments: [true, false])
    func visitingProcessEntersTheTargetSplitWithoutDisturbingZoom(workspace: Bool) async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/private/tmp"
        let first = Ghostty.SurfaceView(handle, baseConfig: config)
        let target = Ghostty.SurfaceView(handle, baseConfig: config)
        let tree = try SplitTree(view: first).inserting(view: target, at: first, direction: .right)
        let owner = TerminalController(app, withSurfaceTree: tree)
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(workspace ? .workspace : .light)
        if !workspace { owner.surfaceTree = .init(root: tree.root, zoomed: .leaf(view: target)) }
        window.makeKeyAndOrderFront(nil)
        let deadline = ContinuousClock.now + .seconds(8)
        func origin() -> WorkspaceProcessOrigin? {
            WorkspaceProcessMonitor.origins().values.first { $0.root.instance == target.id }
        }
        while origin() == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(40)) }
        let source = try #require(origin())
        if workspace {
            owner.sidebar.openCanvas()
            try #require(owner.sidebar.canvas != nil)
        } else {
            try #require(owner.surfaceTree.isZoomed)
        }
        let viewer = TerminalSidebarModel()
        try WorkspaceProcessMonitor.visit(source, from: viewer)
        #expect(viewer.servicePage.error == nil)
        #expect(owner.sidebar.canvas == nil)
        #expect(owner.surfaceTree.isZoomed == !workspace)
        let focusDeadline = ContinuousClock.now + .seconds(2)
        while window.firstResponder !== target && ContinuousClock.now < focusDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(window.firstResponder === target)
    }
}
