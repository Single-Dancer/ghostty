import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceJobProcessTests {
    @Test func interruptVerifiedListenerLeavesShellAndSiblingAlive() async throws {
        let files = try WorkspaceFilesFixture()
        defer { files.cleanUp() }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = files.root.directory.path
        let owner = TerminalController(app, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(.workspace)
        let surface = try #require(owner.surfaceTree.first)
        let terminal = try #require(surface.surfaceModel)
        for _ in 0..<150 where terminal.foregroundPID == nil { try await Task.sleep(for: .milliseconds(40)) }
        let shell = try #require(terminal.foregroundPID.flatMap { TerminalShell.leader(group: pid_t($0)) })
        let services = WorkspaceServices()
        services.attach(owner.sidebar)
        defer { services.detach(owner.sidebar) }
        let command = """
        /bin/sleep 110 & /usr/bin/python3 -c 'import socket,time; s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(); time.sleep(110)'
        """
        terminal.sendText(command)
        terminal.sendKeyEvent(.init(key: .enter))
        owner.sidebar.openServices()
        var rows = [WorkspaceServiceRow]()
        for _ in 0..<40 {
            rows = try await services.sampleJobs().filter { $0.source?.surface == surface.id }
            if rows.count == 2 && rows.contains(where: { $0.primary != nil }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(rows.count == 2)
        let target = try #require(rows.first { $0.primary != nil })
        let endpoint = try #require(target.primary)
        let listener = try #require(target.processes.first?.id)
        let sibling = try #require(rows.first { $0.primary == nil }?.processes.first?.id)
        #expect(target.matches(.running, search: "time.sleep"))
        #expect(target.webURL(endpoint) == nil)
        let request = try #require(target.interruptRequest(generation: services.privacyGeneration))
        try await services.interrupt(request)
        for _ in 0..<100 where WorkspaceProcessID.read(listener.pid) == listener {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(WorkspaceProcessID.read(listener.pid) != listener)
        #expect(WorkspaceProcessID.read(sibling.pid) == sibling)
        #expect(WorkspaceProcessID.read(shell.pid) == shell)
        let sample = try await WorkspaceServiceProbe.shared.read(leaders: [])
        #expect(!sample.conflicts(endpoint))
        do {
            try await services.interrupt(request)
            Issue.record("The expired job must not accept another interrupt")
        } catch WorkspaceServiceError.identity {}
        let current = try await services.sampleJobs()
        let background = try #require(current.first { $0.processes.first?.id == sibling })
        #expect(background.source?.surface == surface.id)
        try await services.interrupt(#require(background.interruptRequest(generation: services.privacyGeneration)))
        for _ in 0..<100 where WorkspaceProcessID.read(sibling.pid) == sibling {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(WorkspaceProcessID.read(sibling.pid) != sibling)
        #expect(WorkspaceProcessID.read(shell.pid) == shell)
    }
}

extension WorkspaceJobProcessTests {
    @Test func cancelIgnoredInterruptAndPrivacyLeaveTheOriginalJobIntact() async throws {
        let files = try WorkspaceFilesFixture()
        defer { files.cleanUp() }
        try files.write("keep-running.py", """
        import signal, socket, time
        signal.signal(signal.SIGINT, lambda *_: open("interrupted", "w").close())
        listeners = [socket.socket(), socket.socket()]
        for listener in listeners:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
        for _ in range(600):
            import os
            if os.path.exists("release"):
                for listener in listeners:
                    listener.close()
            if os.path.exists("finish"):
                break
            time.sleep(0.05)
        """)
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = files.root.directory.path
        let owner = TerminalController(app, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(.workspace)
        window.makeKeyAndOrderFront(nil)
        let surface = try #require(owner.surfaceTree.first)
        let terminal = try #require(surface.surfaceModel)
        try await wait { terminal.foregroundPID != nil }
        terminal.sendText("/usr/bin/python3 keep-running.py")
        terminal.sendKeyEvent(.init(key: .enter))
        owner.sidebar.openServices()
        let page = owner.sidebar.servicePage
        let services = WorkspaceServices.shared
        func task() -> WorkspaceServiceRow? { services.rows.first { $0.source?.surface == surface.id } }
        try await wait { task()?.endpoints.count == 2 }
        let row = try #require(task())
        let identity = try #require(row.processes.first?.id)
        let endpoint = try #require(row.primary)
        let marker = files.root.directory.appendingPathComponent("interrupted").path
        page.selected = row.id
        page.search = "keep-running"
        page.requestInterrupt(row)
        let request = try #require(page.confirmation)
        page.confirmation = nil
        page.confirmInterrupt(request)
        #expect(!FileManager.default.fileExists(atPath: marker))
        page.requestInterrupt(row)
        page.confirmInterrupt(try #require(page.confirmation))
        try await wait { FileManager.default.fileExists(atPath: marker) && page.error != nil }
        #expect(WorkspaceProcessID.read(identity.pid) == identity)
        #expect(task()?.id == row.id)
        page.requestInterrupt(row)
        try #require(page.confirmation != nil)
        surface.passwordInput = true
        services.updateProtection()
        #expect(task() == nil)
        #expect(page.search.isEmpty && page.selected == nil && page.confirmation == nil)
        #expect(services.occupied(endpoint))
        surface.passwordInput = false
        services.updateProtection()
        #expect(!services.outputAllowed(since: request.generation))
        try files.write("release", "")
        services.refresh()
        try await wait { task()?.state == .running && task()?.id == row.id }
        #expect(!services.occupied(endpoint))
        page.source = .services
        #expect(!page.includes(try #require(task()), hidden: false))
        page.source = .all
        #expect(page.includes(try #require(task()), hidden: false))
        owner.sidebar.setMode(.light)
        #expect(task() == nil)
        #expect(WorkspaceProcessID.read(identity.pid) == identity)
        try files.write("finish", "")
        try await wait { WorkspaceProcessID.read(identity.pid) != identity }
    }

    private func wait(line: Int = #line, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(40)) }
        try #require(condition(), "Timed out waiting at line \(line)")
    }
}

extension WorkspaceJobProcessTests {
    // The test host may have no system key window. Simulate only that
    // AppKit input condition, retaining real PTYs and responder routing.
    private final class OriginWindow: TerminalWindow {
        override var isKeyWindow: Bool { true }
    }

    @Test func visitingPortlessJobFromAnotherTaskPageFocusesTheOwningSplit() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/private/tmp"
        let first = Ghostty.SurfaceView(handle, baseConfig: config)
        let second = Ghostty.SurfaceView(handle, baseConfig: config)
        let tree = try SplitTree(view: first).inserting(view: second, at: first, direction: .right)
        let owner = TerminalController(app, withSurfaceTree: tree)
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(.workspace)
        window.makeKeyAndOrderFront(nil)
        let terminal = try #require(second.surfaceModel)
        try await wait { terminal.foregroundPID != nil }
        terminal.sendText("/bin/sleep 60")
        terminal.sendKeyEvent(.init(key: .enter))
        owner.sidebar.selectSession(first)
        owner.sidebar.openServices()
        owner.sidebar.servicePage.search = "independent"
        let origin = OriginWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 560),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        origin.isReleasedWhenClosed = false
        let other = TerminalSidebarModel()
        other.attach(to: origin, config: Ghostty.Config(config: nil))
        other.setMode(.workspace)
        let services = WorkspaceServices.shared
        defer { services.detach(other); origin.close() }
        other.openServices()
        origin.contentView = NSHostingView(rootView: WorkspaceServicesView(model: other, page: other.servicePage))
        origin.orderBack(nil)
        try await wait { services.rows.contains { $0.source?.surface == second.id && $0.name == "sleep" } }
        let job = try #require(services.rows.first { $0.source?.surface == second.id && $0.name == "sleep" })
        let page = other.servicePage
        page.search = "sleep"
        page.selected = job.id
        try #require(origin.isKeyWindow)
        try #require(page.selected == job.id)
        page.use(job, action: .visit, from: other)
        try await wait { page.error != nil || window.firstResponder === second }
        #expect(page.error == nil)
        #expect(window.firstResponder === second)
        #expect(owner.focusedSurface === second)
        #expect(owner.sidebar.servicePage.search == "independent")
        #expect(page.search == "sleep")
        let request = try #require(job.interruptRequest(generation: services.privacyGeneration))
        try await services.interrupt(request)
        try await wait { WorkspaceProcessID.read(request.id.leader.pid) != request.id.leader }
    }
}
