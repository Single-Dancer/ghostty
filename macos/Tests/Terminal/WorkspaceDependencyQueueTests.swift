import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceDependencyQueueTests {
    @Test func returnsFromTheOverviewLaunchOnceAndOnlyInTheActiveWorkspace() async throws {
        let host = try Host()
        defer { host.cleanUp() }
        await host.start()
        let tasks = host.fixture.dispatch.recipients
        #expect(host.attempts == tasks.prefix(2).map(\.id))
        #expect(host.queue.pendingDirectories == [host.fixture.repo.root.path])
        try await host.accept(0)
        await host.queue.advance(from: host.sidebar)
        #expect(host.attempts.count == 2)
        try await host.accept(1)
        host.sidebar.setMode(.light)
        await host.queue.advance(from: host.sidebar)
        host.sidebar.setMode(.workspace)
        host.window.active = false
        await host.queue.advance(from: host.sidebar)
        host.window.active = true
        #expect(host.attempts.count == 2)
        let first = Task { await host.queue.advance(from: host.sidebar) }
        await host.queue.advance(from: host.sidebar)
        await first.value
        #expect(host.attempts == tasks.map(\.id))
        let prompt = try #require(host.prompts[tasks[2].id])
        #expect(prompt.contains("Left") && prompt.contains("Right"))
        #expect(!prompt.contains("sensitive"))
        #expect(host.queue.batches.isEmpty && host.queue.pendingDirectories.isEmpty)
    }

    @Test func lightModeReportsRejectedDispatchWithoutStartingTasks() async throws {
        let host = try Host()
        defer { host.cleanUp() }
        host.sidebar.setMode(.light)
        var rejected = false
        await host.queue.start(host.fixture.dispatch, from: host.sidebar) { _, opened, error in
            #expect(opened == 0)
            #expect(error as? WorkspaceDispatchError == .workspaceRequired)
            rejected = true
            return false
        }
        #expect(rejected)
        #expect(host.attempts.isEmpty)
        #expect(host.queue.batches.isEmpty && host.queue.pendingDirectories.isEmpty)
    }

    @Test func retryAfterPartialCreationNeverResendsSuccessfulAssignments() async throws {
        let host = try Host(parallel: true)
        defer { host.cleanUp() }
        let tasks = host.fixture.dispatch.recipients
        host.failOnce = [tasks[1].id, tasks[3].id]
        await host.start(retry: true)
        #expect(host.retries == [1])
        #expect(host.attempts == [tasks[0].id, tasks[1].id, tasks[1].id])
        try await host.accept(0)
        try await host.accept(1)
        await host.queue.advance(from: host.sidebar)
        let batch = try #require(host.queue.batches.first)
        #expect(batch.failure != nil)
        #expect(batch.pending.recipients.map(\.id) == [tasks[3].id])
        await host.queue.advance(from: host.sidebar)
        #expect(host.attempts.suffix(3) == [tasks[2].id, tasks[3].id, tasks[3].id])
        #expect(host.queue.batches.isEmpty && host.queue.pendingDirectories.isEmpty)
    }

    @Test func cancellingAfterAnOpeningErrorDoesNotLeaveOrphanAssignments() async throws {
        let host = try Host()
        defer { host.cleanUp() }
        host.failOnce = [host.fixture.right.id]
        await host.start()
        #expect(host.retries == [1])
        #expect(host.queue.batches.isEmpty && host.queue.pendingDirectories.isEmpty)
        #expect(host.controller.surfaceTree.first?.id == host.surfaces[host.fixture.left.id]?.id)
        await host.queue.advance(from: host.sidebar)
        #expect(host.attempts.count == 2)
    }

    @Test func cancellingPendingWorkDoesNotCloseTabsOrStartApprovedWork() async throws {
        let host = try Host()
        defer { host.cleanUp() }
        await host.start()
        try await host.accept(0)
        try await host.accept(1)
        host.queue.cancel(try #require(host.queue.batches.first))
        await host.queue.advance(from: host.sidebar)
        #expect(host.queue.pendingDirectories.isEmpty)
        #expect(host.sidebar.dependencySessionIDs.count == 2)
        #expect(host.attempts.count == 2)
    }

    @Test func closingTheWindowDropsPendingWorkEvenWhenUndoRetainsTheSurfaces() async throws {
        let host = try Host()
        defer { host.cleanUp() }
        await host.start()
        #expect(!host.queue.batches.isEmpty)
        host.window.close()
        for _ in 0..<50 where !host.queue.batches.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(host.queue.batches.isEmpty && host.queue.pendingDirectories.isEmpty)
        #expect(host.surfaces.count == 2)
    }

    @Test func unrelatedTabsDoNotKeepAnOrphanQueueAlive() async throws {
        let host = try Host()
        defer { host.cleanUp() }
        let first = host.fixture.left
        let other = host.fixture.right
        let next = WorkspaceTaskDraft(instruction: "review", prerequisites: [first.id])
        let dispatch = try WorkspaceDispatch(
            project: host.fixture.dispatch.project, groupID: nil, trees: [], drafts: [first, other, next], context: ""
        )
        await host.queue.start(dispatch, from: host.sidebar) { _, _, _ in false }
        #expect(!host.queue.batches.isEmpty)
        let remaining = try #require(host.surfaces[other.id])
        host.controller.surfaceTree = .init(view: remaining)
        for _ in 0..<50 where !host.queue.batches.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(host.queue.batches.isEmpty && host.queue.pendingDirectories.isEmpty)
        #expect(host.controller.surfaceTree.first === remaining)
    }

    private final class Window: TerminalWindow {
        var active = true
        override var isKeyWindow: Bool { active }
    }

    /// Use a native controller for ownership, selection and closing. Substitute
    /// only the tab factory, attaching placeholder leaves that never spawn a PTY.
    @MainActor
    private final class Host {
        let fixture: WorkspaceDependencyBatchTests.Fixture
        let controller: TerminalController
        let window: Window
        var sidebar: TerminalSidebarModel { controller.sidebar }
        var failOnce = Set<UUID>()
        var attempts = [UUID]()
        var retries = [Int]()
        var prompts = [UUID: String]()
        var surfaces = [UUID: WorkspaceDependencyBatchTests.AgentSurface]()

        lazy var queue = WorkspaceDependencyQueue(
            catalog: fixture.catalog, decisions: fixture.decisions
        ) { [unowned self] model, task, prompt, _ in
            attempts.append(task.id)
            if failOnce.remove(task.id) != nil { throw WorkspaceLaunchError.cannotCreateTab }
            let surface = try fixture.session()
            try #require(surface.surface == nil)
            surfaces[task.id] = surface
            prompts[task.id] = prompt
            if let first = controller.surfaceTree.first {
                controller.surfaceTree = try controller.surfaceTree.inserting(view: surface, at: first, direction: .right)
            } else {
                controller.surfaceTree = .init(view: surface)
            }
            return (model, surface)
        }

        init(parallel: Bool = false) throws {
            fixture = try WorkspaceDependencyBatchTests.Fixture(parallel: parallel)
            let app = try #require(NSApp.delegate as? AppDelegate).ghostty
            controller = TerminalController(app, withSurfaceTree: .init())
            window = Window(
                contentRect: NSRect(x: 0, y: 0, width: 768, height: 480),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            controller.window = window
            window.delegate = controller
            sidebar.current.window = window
            sidebar.setMode(.workspace)
        }

        func start(retry: Bool = false) async {
            await queue.start(fixture.dispatch, from: sidebar) { _, opened, _ in
                retries.append(opened)
                return retry && retries.count == 1
            }
        }

        func accept(_ index: Int) async throws {
            let surface = try #require(surfaces[fixture.dispatch.recipients[index].id])
            try await fixture.decide(.accepted, on: surface)
        }

        func cleanUp() {
            if window.contentView != nil { window.close() }
            fixture.cleanUp()
        }
    }
}
