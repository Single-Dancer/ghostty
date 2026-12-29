import AppKit
import GhosttyKit
import Testing
import UserNotifications
@testable import Ghostty

struct WorkspacePendingCenterTests {
    private let start = Date(timeIntervalSince1970: 1_750_000_000)
    private let label = WorkspacePendingLabel(tool: "Codex", title: "Task", project: "Atlas", anonymousNumber: nil)

    @Test func earliestOpenRequestOrdersSessionIndependentlyOfDisplayedKind() throws {
        let id = UUID()
        let reply = WorkspacePendingRequest(kind: .reply, date: start)
        let middle = WorkspacePendingRequest(kind: .failure, date: start.addingTimeInterval(2))
        let approval = WorkspacePendingRequest(kind: .approval, date: start.addingTimeInterval(4))
        let other = try #require(WorkspacePendingRow.make(id: UUID(), requests: [middle], label: label))
        let both = try #require(WorkspacePendingRow.make(id: id, requests: [approval, reply], label: label))
        #expect(both.since == start)
        #expect(both.kind == .approval)
        #expect(both.requestCount == 2)
        #expect([other, both].sorted(by: WorkspacePendingRow.ordered).first?.id == id)
        let later = try #require(WorkspacePendingRow.make(id: id, requests: [approval], label: label))
        #expect([later, other].sorted(by: WorkspacePendingRow.ordered).first?.id == other.id)
        let question = try #require(WorkspacePendingRow.make(id: id, requests: [reply], label: label))
        #expect(question.kind == .reply)
        #expect(WorkspacePendingRow.make(id: id, requests: [], label: label) == nil)
    }

    @Test func anonymousRequestsAndPrivateLabelsRevealNeitherGuessesNorTitles() throws {
        let anonymous = WorkspacePendingRequest(kind: .approval, isIdentified: false)
        let masked = WorkspacePendingLabel(tool: "Claude Code", title: "private-title", project: "private-name", anonymousNumber: 9)
        let row = try #require(WorkspacePendingRow.make(id: UUID(), requests: [anonymous, .init(kind: .reply)], label: masked))
        #expect(row.isPrivate)
        #expect(row.title == "Claude Code 9")
        #expect(row.project == nil)
        #expect(row.requestCount == nil)
        var batch = WorkspacePendingBatch()
        batch.add(row.requestIDs, for: row.id)
        let content = batch.content()
        #expect(content.subtitle.isEmpty)
        #expect(content.userInfo.isEmpty)
        #expect(!content.title.contains("private"))
        #expect(!content.body.contains("private"))
        #expect(!content.body.contains("Claude"))
    }

    @Test func snoozeAndUndoAreScopedToTheLiveRequestAndWakeOnce() {
        let agent = WorkspacePendingPresentation()
        let first = WorkspacePendingRequest(kind: .approval, isIdentified: false)
        let next = WorkspacePendingRequest(kind: .reply)
        let deadline = start.addingTimeInterval(300)
        #expect(agent.reconcile([first], now: start).arrivals == [first.id])
        #expect(agent.reconcile([first], now: start).arrivals.isEmpty)
        agent.snooze([first.id], until: deadline)
        let partial = agent.reconcile([first, next], now: start.addingTimeInterval(10))
        #expect(partial.active == [next])
        #expect(partial.deferred == [first])
        #expect(partial.arrivals == [next.id])
        #expect(partial.earliestDeadline == deadline)
        #expect(WorkspacePendingPresentation().reconcile([first], now: start).active == [first])
        #expect(agent.reconcile([first], now: deadline.addingTimeInterval(-1)).deferred == [first])
        #expect(agent.reconcile([first], now: deadline.addingTimeInterval(900)).arrivals == [first.id])
        #expect(agent.reconcile([first], now: deadline.addingTimeInterval(901)).arrivals.isEmpty)
        agent.snooze([first.id], until: .distantFuture)
        #expect(agent.reconcile([], now: deadline).earliestDeadline == nil)
        #expect(agent.reconcile([next], now: .distantFuture).active == [next])
    }

    @Test func localDeadlinesSpanDaylightSavingAndMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 23, minute: 55)))
        let tomorrow = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 9)))
        #expect(WorkspacePendingSnooze.tomorrow.deadline(from: now, calendar: calendar) == tomorrow)
        #expect(WorkspacePendingSnooze.fiveMinutes.deadline(from: now) == now.addingTimeInterval(300))
        #expect(WorkspacePendingSnooze.fifteenMinutes.deadline(from: now) == now.addingTimeInterval(900))
        #expect(WorkspacePendingSnooze.oneHour.deadline(from: now) == now.addingTimeInterval(3600))
    }

    @Test func notificationBatchHasAFixedWindowAndNeverRetargetsANewerTurn() throws {
        let first = try #require(WorkspacePendingRow.make(id: UUID(), requests: [.init(kind: .reply)], label: label))
        let second = try #require(WorkspacePendingRow.make(id: UUID(), requests: [.init(kind: .failure)], label: label))
        let later = try #require(WorkspacePendingRow.make(id: first.id, requests: [.init(kind: .approval)], label: label))
        var batch = WorkspacePendingBatch()
        batch.add(first.requestIDs, for: first.id)
        var queue = WorkspacePendingCoalescer()
        queue.update(rows: [first], arrivals: batch, background: true, now: start)
        batch.add(second.requestIDs, for: second.id)
        queue.update(rows: [first, second], arrivals: batch, background: true, now: start.addingTimeInterval(4.99))
        #expect(queue.takeDue(at: start.addingTimeInterval(4.999)) == nil)
        #expect(queue.takeDue(at: start.addingTimeInterval(5)) == batch)
        #expect(queue.takeDue(at: start.addingTimeInterval(5.01)) == nil)
        #expect(batch.live(in: [later]).isEmpty)
        #expect(batch.live(in: [later, second]).requests == [second.id: second.requestIDs])
        queue.update(rows: [first, second], arrivals: batch, background: true, now: start)
        queue.update(rows: [second], arrivals: .init(), background: true, now: start.addingTimeInterval(3))
        #expect(queue.takeDue(at: start.addingTimeInterval(5))?.requests == [second.id: second.requestIDs])
        queue.update(rows: [first, second], arrivals: batch, background: true, now: start)
        queue.update(rows: [first, second], arrivals: .init(), background: false, now: start.addingTimeInterval(5))
        #expect(queue.takeDue(at: .distantFuture) == nil)
    }

    @Test func delayedTimerDoesNotCombineTwoAlertWindows() throws {
        let first = try #require(WorkspacePendingRow.make(id: UUID(), requests: [.init(kind: .reply)], label: label))
        let second = try #require(WorkspacePendingRow.make(id: UUID(), requests: [.init(kind: .approval)], label: label))
        let earlier = WorkspacePendingBatch(requests: [first.id: first.requestIDs])
        let later = WorkspacePendingBatch(requests: [second.id: second.requestIDs])
        var queue = WorkspacePendingCoalescer()
        queue.update(rows: [first], arrivals: earlier, background: true, now: start)
        let due = queue.update(rows: [first, second], arrivals: later, background: true, now: start.addingTimeInterval(6))
        #expect(due == earlier)
        #expect(queue.takeDue(at: start.addingTimeInterval(10)) == nil)
        #expect(queue.takeDue(at: start.addingTimeInterval(11)) == later)
    }

    @MainActor
    @Test(.enabled("Requires a Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func managedAgentsDoNotAlsoForwardRawTerminalNotifications() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        for tool in [nil, WorkspaceAgent.codex, .claude] {
            var config = Ghostty.SurfaceConfiguration()
            config.workingDirectory = directory.path
            config.workspaceProjectDirectory = directory
            config.inheritedWorkspaceProjectID = UUID()
            config.workspaceAgent = tool
            config.command = "/bin/sleep 30"
            let owner = TerminalController(app, withBaseConfig: config)
            let window = try #require(owner.window)
            defer { window.close() }
            window.tabbingIdentifier = UUID().uuidString
            let surface = try #require(owner.surfaceTree.first)
            try #require(surface.workspaceAgent?.tool == tool)
            owner.sidebar.setMode(.workspace)
            #expect(surface.allowsTerminalNotifications == (tool == nil))
            owner.sidebar.setMode(.light)
            #expect(surface.allowsTerminalNotifications)
            owner.sidebar.setMode(.workspace)
            #expect(surface.allowsTerminalNotifications == (tool == nil))
        }
    }

    @MainActor
    @Test(.enabled("Requires a Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func backgroundPasswordPromptProtectsAnAlreadySelectedRequest() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        config.workingDirectory = directory.path
        config.workspaceProjectDirectory = directory
        config.inheritedWorkspaceProjectID = UUID()
        config.workspaceAgent = .codex
        config.workspaceTitle = "Private task"
        config.command = "/bin/sh -c 'stty icanon -echo && echo prompt-ready; exec /bin/sleep 30'"
        let owner = TerminalController(app, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        window.tabbingIdentifier = UUID().uuidString
        owner.sidebar.setMode(.workspace)
        let surface = try #require(owner.surfaceTree.first)
        let agent = try #require(surface.workspaceAgent)
        for _ in 0..<125 {
            if surface.cachedVisibleContents.get().contains("prompt-ready") { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        try #require(surface.cachedVisibleContents.get().contains("prompt-ready"))
        // A background PTY can change its mode after the focus-driven observer stops.
        surface.passwordInput = false
        agent.exit(failed: true)
        let old = try #require(WorkspacePendingRow.make(
            id: agent.instanceID, requests: agent.status.pendingRequests, label: label
        ))
        let center = WorkspacePendingCenter.shared
        center.refresh()
        let live = try #require(center.snapshot.pending.first { $0.id == agent.instanceID })
        #expect(live.isPrivate)
        #expect(live.project == nil)
        #expect(center.preview(old) == nil)
        #expect(center.resolve(old)?.surface === surface)
    }

    @MainActor
    @Test(.enabled("Requires a Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func liveMembershipIncludesHiddenSidebarsAndExcludesLightAndClosedWindows() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let center = WorkspacePendingCenter.shared
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let owners = (0..<3).map { _ in TerminalController(app, withBaseConfig: config) }
        defer { owners.forEach { $0.window?.close() } }
        for owner in owners {
            let window = try #require(owner.window)
            window.tabbingIdentifier = UUID().uuidString
            owner.sidebar.setMode(.workspace)
            owner.sidebar.setVisible(false)
        }
        owners[2].sidebar.setMode(.light)
        #expect(center.workspaces.filter(owners.contains).count == 2)
        #expect(!center.workspaces.contains(owners[2]))
        owners[2].sidebar.setMode(.workspace)
        #expect(center.workspaces.filter(owners.contains).count == 3)
        owners[1].window?.close()
        #expect(!center.workspaces.contains(owners[1]))
    }
}
