import AppKit
import Testing
@testable import Ghostty

struct WorkspaceConductorTests {
    @Test func batchesNeverDecodeAsObservationEvents() throws {
        let bytes = try JSONEncoder().encode(WorkspaceConductorCLI.Request.watch)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(WorkspaceAgentChannel.Message.self, from: bytes)
        }
        let route = UUID()
        #expect(WorkspaceConductorCLI.path(route) != "/tmp/ghostty-\(route.uuidString).sock")
        for action in ["approve", "accept", "input", "read", "close", "execute"] {
            let data = Data("{\"\(action)\":{}}".utf8)
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(WorkspaceConductorCLI.Request.self, from: data)
            }
        }
    }

    @Test func reportsDoNotSerializeTaskBodies() throws {
        let result = WorkspaceConductorReport.Result(id: UUID(), state: .approval, head: "abcdef", test: "Passed", evidence: UUID())
        let report = WorkspaceConductorReport(batch: UUID(), revision: 1, sequence: 4, tasks: [result])
        let bytes = try JSONEncoder().encode(report)
        let fields = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let row = try #require((fields["tasks"] as? [[String: Any]])?.first)
        #expect(Set(row.keys) == ["id", "state", "head", "test", "evidence"])
        #expect(row["state"] as? String == "approval")
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func detachedAndEndedAgentsCannotObtainANewGrant() throws {
        let fixture = try WorkspaceDependencyBatchTests.Fixture()
        defer { fixture.cleanUp() }
        let ended = try fixture.session()
        #expect(throws: WorkspaceLaunchError.invalidConfiguration) {
            try WorkspaceConductor(surface: ended, project: fixture.dispatch.project, catalog: fixture.catalog)
        }
        #expect(ended.workspaceAgent?.conductor == nil)
    }

    @MainActor
    @Test func plansAreBoundedLocalAndPreserveStartedTasks() throws {
        typealias Plan = WorkspaceConductorPlan
        let fixture = try WorkspaceDependencyBatchTests.Fixture()
        defer { fixture.cleanUp() }
        let project = fixture.dispatch.project
        let ids = [UUID(), UUID()]
        func work(_ index: Int, at path: String = ".", after dependencies: [UUID] = []) -> Plan.Work {
            .init(id: ids[index], name: "Task", tool: .codex, directory: path, worktree: nil,
                  instruction: "Read", success: "Verified", prerequisites: dependencies)
        }
        let plan = Plan(batch: UUID(), revision: 0, tasks: [work(0), work(1, after: [ids[0]])])
        func prepare(_ tasks: [Plan.Work], excluding: Set<UUID> = []) throws -> WorkspaceDispatch {
            try Plan(batch: plan.batch, revision: 1, tasks: tasks)
                .prepare(project: project, catalog: fixture.catalog, trees: [], excluding: excluding)
        }
        let bytes = try JSONEncoder().encode(plan)
        #expect(try Plan.parse(bytes) == plan)
        var body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var rows = try #require(body["tasks"] as? [[String: Any]])
        rows[0]["approve"] = true
        body["tasks"] = rows
        #expect(throws: WorkspaceLaunchError.invalidConfiguration) {
            try Plan.parse(JSONSerialization.data(withJSONObject: body))
        }
        #expect(try prepare(plan.tasks).recipients.map(\.id) == ids)
        #expect(throws: WorkspaceLaunchError.invalidConfiguration) { try prepare(plan.tasks, excluding: [ids[0]]) }
        #expect(throws: WorkspaceDispatchError.invalidDependencies) {
            try prepare([work(0, after: [ids[1]]), work(1, after: [ids[0]])])
        }
        #expect(throws: (any Error).self) { try prepare([work(0, at: "missing")]) }
        #expect(throws: (any Error).self) { try prepare([work(0, at: "..")]) }
        let child = project.directory.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        _ = try fixture.catalog.add(child)
        #expect(throws: WorkspaceLaunchError.outsideProject) { try prepare([work(0, at: "nested")]) }
        let changed = Plan(batch: plan.batch, revision: 1, tasks: [work(0), work(1)])
        #expect(changed.allowsReplacing(plan, launched: [ids[0]]))
        #expect(!changed.allowsReplacing(plan, launched: [ids[1]]))
    }

    @MainActor
    @Test func revokedPromptsAreConsumedBeforeUndo() throws {
        let fixture = try WorkspaceDependencyBatchTests.Fixture()
        defer { fixture.cleanUp() }
        let root = try #require(fixture.dispatch.recipients.first?.root)
        let assignment = WorkspaceAssignment("do not send", root: root)
        assignment.canStart = { false }
        #expect(throws: WorkspaceLaunchError.invalidConfiguration) { try assignment.takeForLaunch() }
        #expect(try assignment.takeForLaunch() == nil)
    }

    @MainActor
    @Test func revisedPlanOnlyReclaimsUndeliveredAssignments() throws {
        let fixture = try WorkspaceDependencyBatchTests.Fixture()
        defer { fixture.cleanUp() }
        let root = try #require(fixture.dispatch.recipients.first?.root)
        let pending = WorkspaceAssignment("pending", root: root)
        let undo = pending
        pending.canStart = { true }
        #expect(!pending.delivered)
        pending.cancelBeforeLaunch()
        #expect(throws: WorkspaceLaunchError.invalidConfiguration) { try undo.takeForLaunch() }
        #expect(!pending.delivered)

        let started = WorkspaceAssignment("once", root: root)
        started.canStart = { true }
        #expect(try started.takeForLaunch() == "once")
        started.cancelBeforeLaunch()
        #expect(started.delivered)
        #expect(try started.takeForLaunch() == nil)
        #expect(started.delivered)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func deferredTabRemainsRetryableUntilThePromptIsDelivered() throws {
        let fixture = try WorkspaceDependencyBatchTests.Fixture()
        defer { fixture.cleanUp() }
        let recipient = try #require(fixture.dispatch.recipients.first)
        let assignment = WorkspaceAssignment(recipient.prompt, root: recipient.root)
        assignment.canStart = { true }
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = fixture.dispatch.project.id
        config.workspaceAgent = recipient.tool
        config.workspaceAssignment = assignment
        config.workingDirectory = "/dev/null"
        let app = try #require((NSApp.delegate as? AppDelegate)?.ghostty.app)
        let surface = Ghostty.SurfaceView(app, baseConfig: config)
        let task = WorkspaceConductorTask(recipient, project: fixture.dispatch.project.id, surface: surface) {}
        #expect(task.undelivered)
        #expect(task.needsRetry)
        #expect(task.result().state == .failed)
        task.cancelBeforeLaunch()
        #expect(throws: WorkspaceLaunchError.invalidConfiguration) { try assignment.takeForLaunch() }

        let replacement = WorkspaceAssignment(recipient.prompt, root: recipient.root)
        config.workspaceAssignment = replacement
        let next = Ghostty.SurfaceView(app, baseConfig: config)
        let retried = WorkspaceConductorTask(recipient, project: fixture.dispatch.project.id, surface: next) {}
        #expect(try replacement.takeForLaunch() == recipient.prompt)
        #expect(!retried.undelivered)
        #expect(!retried.needsRetry)
        #expect(retried.result().state == .unknown)
        #expect(try replacement.takeForLaunch() == nil)
    }

    @Test func reworkRequiresANewTaskAndRetargetsOnlyUnstartedDependents() {
        typealias Plan = WorkspaceConductorPlan
        func task(after prerequisites: [UUID] = [], id: UUID = UUID()) -> Plan.Work {
            .init(id: id, name: "Task", tool: .codex, directory: ".", worktree: nil,
                  instruction: "Read", success: "Verified", prerequisites: prerequisites)
        }
        let original = task()
        let pending = task(after: [original.id])
        let prior = Plan(batch: UUID(), revision: 0, tasks: [original, pending])
        let rework = task()
        let revised = Plan(batch: prior.batch, revision: 1, tasks: [original, rework, task(after: [rework.id], id: pending.id)])
        #expect(revised.allowsReplacing(prior, launched: [original.id]))
        #expect(!revised.allowsReplacing(prior, launched: [original.id, pending.id]))
        #expect(WorkspaceConductorReport.Result.State.superseded.nextStep == WorkspaceConductorReport.Result.State.rejected.nextStep)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func missingEvidenceCanBeReadAgainAcrossWindows() async throws {
        let fixture = try WorkspaceDependencyBatchTests.Fixture()
        defer { fixture.cleanUp() }
        let surface = try fixture.session(failed: true)
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let owner = TerminalController(app, withSurfaceTree: .init(view: surface))
        let other = TerminalController(app, withSurfaceTree: .init(view: try fixture.session()))
        let window = try #require(owner.window)
        let source = try #require(other.window)
        defer { window.close(); source.close() }
        window.tabbingIdentifier = UUID().uuidString
        source.tabbingIdentifier = UUID().uuidString
        owner.sidebar.setMode(.workspace)
        other.sidebar.setMode(.workspace)
        var attempts = 0
        let decisions = WorkspaceAcceptanceStore { agent, revision in
            attempts += 1
            if attempts == 1 { throw GitChangeReadError.indexChanged }
            return try await agent.result(for: revision)
        }
        let recipient = try #require(fixture.dispatch.recipients.first)
        let task = WorkspaceConductorTask(recipient, project: fixture.dispatch.project.id, surface: surface, decisions: decisions) {}
        #expect(!other.sidebar.dependencySessionIDs.contains(surface.id))
        #expect(task.sessionID == surface.id)
        await task.verify(in: fixture.catalog)
        #expect(task.result().evidence == nil)
        await task.verify(in: fixture.catalog)
        #expect(task.result().evidence == surface.agent?.taskID)

        // Another session in the same directory cannot take the first task's place.
        surface.agent = try fixture.session().agent
        #expect(task.sessionID == nil)
        #expect(!task.openSession(from: other.sidebar))
        #expect(task.result().evidence == nil)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func openSessionRevealsAnIdleCanvasAndProtectsEditorsAcrossWindows() throws {
        let fixture = try WorkspaceDependencyBatchTests.Fixture()
        defer { fixture.cleanUp() }
        // The live canvas reconciles against the host's catalog. A random
        // editing ID would disappear on the first layout pass.
        let catalog = WorkspaceCatalog.shared
        let project = try catalog.add(fixture.repo.root)
        defer { catalog.remove(project.id) }
        let note = try catalog.saveGroup(in: project.id, name: "Pending review")
        catalog.setCanvasNote("Keep this draft", for: note)
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession = .init(projectID: project.id, groupID: note)
        config.workingDirectory = "/dev/null"
        let surface = WorkspaceDependencyBatchTests.AgentSurface(try #require(app.app), baseConfig: config)
        config.workingDirectory = project.directory.path
        config.workspaceProjectDirectory = project.directory
        surface.agent = try WorkspaceAgentSession(.codex, surface: surface, config: &config)
        let owner = TerminalController(app, withSurfaceTree: .init(view: surface))
        let other = TerminalController(app, withSurfaceTree: .init(view: try fixture.session()))
        let window = try #require(owner.window)
        let source = try #require(other.window)
        defer { window.close(); source.close() }
        window.tabbingIdentifier = UUID().uuidString
        source.tabbingIdentifier = UUID().uuidString
        owner.sidebar.setMode(.workspace)
        other.sidebar.setMode(.workspace)
        let recipient = try #require(fixture.dispatch.recipients.first)
        let task = WorkspaceConductorTask(recipient, project: project.id, surface: surface) {}
        owner.sidebar.openCanvas()
        let canvas = try #require(owner.sidebar.canvas)
        canvas.update(size: CGSize(width: 800, height: 600))
        try #require(canvas.ids.contains(note))
        window.orderOut(nil)
        canvas.editNote(note)
        try #require(canvas.editing == note)
        try #require(canvas.selection == [note])
        try #require(!window.isVisible)
        #expect(!task.openSession(from: other.sidebar))
        #expect(canvas.editing == note)
        #expect(canvas.selection == [note])
        #expect(!window.isVisible)
        canvas.editing = nil
        canvas.selection = []

        let input = NSView()
        let mounted = WorkspaceCanvasInline(surface: surface, in: input, frame: CGRect(x: 0, y: 0, width: 360, height: 240))
        canvas.inline = mounted
        #expect(!task.openSession(from: other.sidebar))
        #expect(canvas.inline === mounted)
        canvas.endInline()

        owner.commandPaletteIsShowing = true
        #expect(!task.openSession(from: other.sidebar))
        #expect(owner.commandPaletteIsShowing)
        owner.commandPaletteIsShowing = false
        #expect(!window.isVisible)
        try #require(task.openSession(from: other.sidebar))
        #expect(window.isVisible)
        #expect(canvas.selection == [surface.id])
        #expect(window.firstResponder !== surface)
    }
}
