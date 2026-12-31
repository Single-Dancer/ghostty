import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceProcessTests {
    @Test func processViewIncludesShellAndWorkersWithTheirOwnSession() async throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "/usr/bin/python3 -c 'import os,time; os.setsid(); print(os.getpid(), flush=True); time.sleep(20)' & wait"]
        let output = Pipe()
        shell.standardOutput = output
        try shell.run()
        defer { if shell.isRunning { shell.terminate() } }
        let leader = try #require(WorkspaceProcessID.read(shell.processIdentifier))
        let data = output.fileHandleForReading.availableData
        let message = try #require(String(data: data, encoding: .utf8))
        let worker = try #require(pid_t(message.trimmingCharacters(in: .whitespacesAndNewlines)))
        let identity = try #require(WorkspaceProcessID.read(worker))
        defer { if WorkspaceProcessID.read(worker) == identity { kill(worker, SIGTERM) } }
        let source = WorkspaceServiceSource(
            window: ObjectIdentifier(shell), surface: UUID(), projectID: nil, foreground: leader.pid,
            tty: 34, agentID: nil, taskID: nil, title: "Shell", checkout: nil, shell: leader, session: getsid(leader.pid)
        )
        let candidates = try WorkspaceJobProbe.candidates([source])
        #expect(candidates.contains(leader.pid))
        #expect(candidates.contains(worker))
        #expect(WorkspaceServicePage.Source.allCases.contains { $0.title == localized("Processes") })
    }
}

extension WorkspaceProcessTests {
    @Test func reparentingPreservesIdentityAndReusedPIDsDoNotMatch() async throws {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "/bin/sleep 30 & echo $!; read -r _"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let message = try #require(String(data: output.fileHandleForReading.availableData, encoding: .utf8))
        let pid = try #require(pid_t(message.trimmingCharacters(in: .whitespacesAndNewlines)))
        let worker = try #require(WorkspaceProcessID.read(pid))
        defer { if WorkspaceProcessID.read(pid) == worker { kill(pid, SIGTERM) } }
        let index = WorkspaceProcessIndex()
        let leader = try #require(WorkspaceProcessID.read(process.processIdentifier))
        let root = WorkspaceProcessIndex.Root(id: leader, instance: UUID())
        let initial = try await index.sample([root])
        #expect(initial[worker] == root)
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        let detached = try await index.sample([])
        #expect(detached[worker] == root)
        #expect(detached[leader] == nil)
        let other = WorkspaceProcessID(pid: pid, seconds: worker.seconds + 1, microseconds: 0)
        let unrelated = try await WorkspaceProcessIndex().sample([.init(id: other, instance: UUID())])
        #expect(unrelated.isEmpty)
    }

    @Test func inheritedSurfaceIDRecoversAnUnobservedOrphanAndIgnoresArguments() async throws {
        let root = Process()
        root.executableURL = URL(fileURLWithPath: "/bin/sleep")
        root.arguments = ["30"]
        root.environment = ["GHOSTTY_SURFACE_ID": "0x0123456789abcdef"]
        try root.run()
        defer { if root.isRunning { root.terminate() } }
        let leader = try #require(WorkspaceProcessID.read(root.processIdentifier))
        let origin = WorkspaceProcessIndex.Root(id: leader, instance: UUID(), surfaceID: 0x0123456789abcdef)
        let script = Process()
        let output = Pipe()
        script.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        script.arguments = ["-c", """
        import os, subprocess, sys
        for env in [os.environ, {}]:
            args = [sys.executable, "-c", "import time; time.sleep(30)", "GHOSTTY_SURFACE_ID=0x0123456789abcdef"]
            child = subprocess.Popen(args, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            print(child.pid)
        """]
        script.environment = root.environment
        script.standardOutput = output
        try script.run()
        script.waitUntilExit()
        let message = try #require(String(data: output.fileHandleForReading.availableData, encoding: .utf8))
        let children = message.split(separator: "\n").compactMap { pid_t($0) }.compactMap(WorkspaceProcessID.read)
        defer { for child in children where WorkspaceProcessID.read(child.pid) == child { kill(child.pid, SIGTERM) } }
        try #require(children.count == 2)
        let sample = try await WorkspaceProcessIndex().sample([origin], recoverOrphans: true)
        #expect(sample[children[0]] == origin)
        #expect(sample[children[1]] == nil)
    }
}

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceProcessTerminalTests {
    @Test func compactAndLittleAreVisibleOnlyInsideWorkspaceAndRespectPrivacy() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/private/tmp"
        let compact = TerminalController(app, withBaseConfig: config)
        let window = try #require(compact.window)
        defer { window.close() }
        compact.sidebar.setMode(.light)
        window.makeKeyAndOrderFront(nil)
        let lightSurface = try #require(compact.surfaceTree.first)
        let little = LittleTasks.shared.create(app, directory: "/private/tmp")
        little.animateIn()
        defer { little.window?.close() }
        let littleSurface = try #require(little.surfaceTree.first)
        for surface in [lightSurface, littleSurface] {
            let terminal = try #require(surface.surfaceModel)
            try await wait { terminal.foregroundPID != nil }
            if surface === lightSurface {
                terminal.sendText("""
                /usr/bin/python3 -c 'import subprocess,sys; subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)", "detached-process-fixture"], start_new_session=True)' ; /bin/sleep 25
                """)
            } else {
                terminal.sendText("/bin/sleep 25")
            }
            terminal.sendKeyEvent(.init(key: .enter))
        }
        let workspace = TerminalController(app, withBaseConfig: config)
        let viewer = try #require(workspace.window)
        defer { viewer.close() }
        workspace.sidebar.setMode(.workspace)
        viewer.makeKeyAndOrderFront(nil)
        let page = workspace.sidebar.servicePage
        page.source = .processes
        workspace.sidebar.openServices()
        let services = WorkspaceServices.shared
        func worker(_ view: Ghostty.SurfaceView) -> WorkspaceServiceRow? {
            services.processRows.first { $0.processOrigin?.root.instance == view.id && $0.name == "sleep" }
        }
        try await wait { worker(lightSurface) != nil && worker(littleSurface) != nil }
        let light = try #require(worker(lightSurface))
        let small = try #require(worker(littleSurface))
        #expect(light.processOrigin?.kind == .compact)
        #expect(small.processOrigin?.kind == .little)
        #expect(light.interruptRequest(generation: services.privacyGeneration) == nil)
        #expect(small.interruptRequest(generation: services.privacyGeneration) == nil)
        #expect(compact.sidebar.mode == .light && !compact.sidebar.showsServices)
        #expect(page.includes(light, hidden: false) && !page.includes(light, hidden: true))
        let root = try #require(light.processOrigin?.root)
        #expect(root.surfaceID != nil && root.surfaceID != 0)
        let detached = try #require(services.processRows.first {
            $0.processOrigin?.root == root && $0.processOrigin?.kind == .detached &&
                $0.processes.first?.commandLine?.contains("detached-process-fixture") == true
        })
        let child = try #require(detached.processes.first?.id)
        defer { if WorkspaceProcessID.read(child.pid) == child { kill(child.pid, SIGTERM) } }
        #expect(detached.processOrigin?.canVisit == false)
        #expect(detached.interruptRequest(generation: services.privacyGeneration) == nil)
        page.search = "sleep"
        page.selected = small.id
        littleSurface.passwordInput = true
        services.updateProtection()
        #expect(services.processRows.isEmpty && page.selected == nil && page.search.isEmpty)
        littleSurface.passwordInput = false
        services.updateProtection()
        services.refresh()
        try await wait { worker(lightSurface) != nil }
        try WorkspaceProcessMonitor.visit(#require(light.processOrigin), from: workspace.sidebar)
        try await wait { window.firstResponder === lightSurface }
        #expect(compact.sidebar.mode == .light && !compact.sidebar.showsServices)
        try WorkspaceProcessMonitor.visit(#require(small.processOrigin), from: workspace.sidebar)
        try await wait { little.visible && little.window?.firstResponder === littleSurface }
    }

    private func wait(line: Int = #line, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition(), "Timed out at line \(line)")
    }
}

extension WorkspaceProcessTests {
    @Test func processTreeExposesArbitraryAgentDescendantsAndKeepsSearchResultsReachable() throws {
        let model = TerminalSidebarModel()
        let page = model.servicePage
        page.source = .processes
        var sample = WorkspaceServiceSnapshot()
        let shell = WorkspaceProcessID(pid: 200, seconds: 100, microseconds: 0)
        let root = WorkspaceProcessIndex.Root(id: shell, instance: UUID())
        let source = WorkspaceProcessOrigin(root: root, kind: .workspace, title: "Shell · ttys003")
        for (index, name) in ["zsh", "codex", "codex-helper", "claude", "custom-worker"].enumerated() {
            let id = WorkspaceProcessID(pid: shell.pid + pid_t(index), seconds: 100 + UInt64(index), microseconds: 0)
            sample.origins[id] = root
            sample.processes[id] = .init(id: id, group: shell.pid, tty: 34, foreground: shell.pid, ancestors: [shell.pid],
                                         name: name, directory: nil, memory: nil, cpu: nil, parent: id.pid - 1)
        }
        let rows = sample.processRows(origins: [root: source], projects: [])
        let nodes = WorkspaceProcessTree.nodes(rows, collapsed: [])
        #expect(nodes.map(\.depth) == [0, 1, 2, 3, 4])
        #expect(WorkspaceProcessTree.nodes(rows, collapsed: [shell]).map(\.id) == [shell])
        page.search = "204"
        let matches = rows.filter { page.includes($0, hidden: false) }
        #expect(WorkspaceProcessTree.nodes(matches, collapsed: [shell]).map(\.row.name) == ["custom-worker"])
        #expect(rows.allSatisfy { $0.interruptRequest(generation: 0) == nil })
        page.search = ""
        let host = NSHostingView(rootView: WorkspaceTaskPanes(
            model: model, page: page, projects: [], rows: rows, tasks: [], protected: false, width: 390, privacyGeneration: 0
        ).frame(width: 390, height: 600))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        try probe.send(.leftMouseDown, x: 21, y: 59)
        try probe.send(.leftMouseUp, x: 21, y: 59)
        #expect(page.selected == nil)
        page.search = "worker"
        try probe.wait("Search reveals the collapsed child") { host.visibleRect.width == 390 }
        try probe.send(.leftMouseDown, x: 135, y: 203)
        try probe.send(.leftMouseUp, x: 135, y: 203)
        try probe.wait("Child opens its own details") { page.selected == rows.last?.id }
    }
}
