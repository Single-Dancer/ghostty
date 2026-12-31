import AppKit
import Combine
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceServicePollingTests {
    private final class VisibilityWindow: TerminalWindow {
        private var visibleForTest = false
        override var occlusionState: NSWindow.OcclusionState { visibleForTest ? .visible : [] }

        func reveal() {
            visibleForTest = true
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    private func makeWindow() -> VisibilityWindow {
        let window = VisibilityWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func makeWorkspace(_ window: VisibilityWindow) -> TerminalSidebarModel {
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        sidebar.attach(to: window, config: Ghostty.Config(config: nil))
        WorkspaceServices.shared.detach(sidebar)
        return sidebar
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func onlyAnAttachedWorkspaceResumesTheHiddenServiceList() async {
        let workspace = makeWindow()
        let other = makeWindow()
        defer {
            workspace.close()
            other.close()
        }
        let model = makeWorkspace(workspace)
        let services = WorkspaceServices(littleTasks: LittleTasks())
        services.attach(model)
        defer { services.detach(model) }
        await drainMainQueue()

        var publications = 0
        let observer = services.$rows.dropFirst().sink { _ in publications += 1 }
        defer { observer.cancel() }
        other.reveal()
        await drainMainQueue()
        #expect(publications == 0)
        workspace.reveal()
        await drainMainQueue()
        #expect(publications > 0)
    }

    @Test func retainedLittleTerminalOnlyWakesScanningForARunningCommand() async throws {
        let workspace = makeWindow()
        defer { workspace.close() }
        let model = makeWorkspace(workspace)
        let little = LittleTasks()
        let controller = little.create(try #require(NSApp.delegate as? AppDelegate).ghostty)
        defer { little.remove(controller) }
        let session = controller.sessionID
        little.update(.init(id: session, session: session, commandID: nil, start: Date(), state: .draft))
        let services = WorkspaceServices(littleTasks: little)
        var publications = 0
        let observer = services.$rows.dropFirst().sink { _ in publications += 1 }
        defer {
            observer.cancel()
            services.detach(model)
        }
        services.attach(model)
        await drainMainQueue()
        little.update(.init(id: UUID(), session: session, commandID: 1, start: Date(), state: .failed(1)))
        services.refresh()
        await drainMainQueue()
        #expect(publications == 0)

        var running = LittleTask(id: UUID(), session: session, commandID: 2, start: Date(), state: .running)
        little.update(running)
        await drainMainQueue()
        try #require(publications > 0)
        for _ in 0..<125 where services.loading { try await Task.sleep(for: .milliseconds(40)) }
        try #require(!services.loading)
        let beforeOutput = publications
        running.output = "progress"
        little.update(running)
        await drainMainQueue()
        #expect(publications == beforeOutput)

        running.state = .failed(1)
        little.update(running)
        services.refresh()
        await drainMainQueue()
        #expect(publications == beforeOutput)
    }

    @Test func hiddenWorkspacesScanForServicesButNotBuildsOrTests() async throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let workspace = makeWindow()
        defer { workspace.close() }
        let model = makeWorkspace(workspace)
        let services = WorkspaceServices(commands: fixture.commands, littleTasks: LittleTasks())
        services.attach(model)
        defer { services.detach(model) }
        var publications = 0
        let observer = services.$rows.dropFirst().sink { _ in publications += 1 }
        defer { observer.cancel() }

        for kind in [WorkspaceCommand.Kind.build, .test] {
            let command = WorkspaceCommand(name: kind.rawValue, text: "exec /bin/sleep 60", kind: kind)
            try fixture.commands.change(projectID: fixture.project.id, from: nil, to: command)
            let run = try fixture.commands.run(command, projectID: fixture.project.id, root: fixture.files.root)
            await drainMainQueue()
            try #require(run.state.active)
            #expect(publications == 0)
        }

        let target = try fixture.add("Service")
        await drainMainQueue()
        #expect(publications == 0)
        _ = try await fixture.commands.startService(target, in: fixture.catalog)
        await drainMainQueue()
        #expect(publications > 0)
    }
}
