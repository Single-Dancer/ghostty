import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct TerminalShellRootTests {
    @Test func aPipelineWithAnExitedGroupLeaderKeepsItsTerminalRoot() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/private/tmp"
        config.command = "/bin/bash --noprofile --norc -i"
        let owner = TerminalController(app, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        let surface = try #require(owner.surfaceTree.first)
        let terminal = try #require(surface.surfaceModel)
        func root() -> WorkspaceProcessIndex.Root? {
            WorkspaceProcessMonitor.currentRoots().first { $0.instance == surface.id }
        }
        let ready = ContinuousClock.now + .seconds(5)
        while root() == nil && ContinuousClock.now < ready { try await Task.sleep(for: .milliseconds(25)) }
        let original = try #require(root())
        let prior = WorkspaceProcessIndex()
        _ = try await prior.sample([original])

        // Bash keeps the first process's group in the foreground after reaping
        // that process. The sleep must still be attached to the original PTY.
        terminal.sendText("/usr/bin/true | /bin/sleep 10")
        terminal.sendKeyEvent(.init(key: .enter))
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            guard let group = terminal.foregroundPID.flatMap({ pid_t(exactly: $0) }),
                  group > 1, getsid(group) == -1, errno == ESRCH,
                  let pid = WorkspaceJobProbe.members(of: group)?.first,
                  let worker = WorkspaceProcessID.read(pid) else {
                try await Task.sleep(for: .milliseconds(25))
                continue
            }
            let current = try #require(root())
            #expect(current == original)
            #expect(WorkspaceProcessMonitor.origins()[current]?.canVisit == true)
            for index in [prior, WorkspaceProcessIndex()] {
                let sample = try await index.sample([current])
                #expect(sample[worker] == original)
            }
            #expect(TerminalShell.idleLeader(group: group) == nil)
            return
        }
        Issue.record("No live foreground pipeline with an exited group leader")
    }
}
