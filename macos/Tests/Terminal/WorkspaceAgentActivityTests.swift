import Foundation
import Testing
@testable import Ghostty

struct WorkspaceAgentActivityTests {
    @Test func phasesAndDecisionsDriveTheBoardIndependentlyOfUnread() {
        var status = WorkspaceAgentStatus()
        func stage(_ decision: WorkspaceAcceptanceDecision? = nil) -> WorkspaceTaskStage {
            WorkspaceTaskStage(status: status, decision: decision)
        }
        #expect(stage() == .waiting)
        status.apply(.init(.started))
        #expect(stage() == .waiting)
        status.apply(.init(.submitted))
        #expect(stage(.accepted) == .running)
        status.apply(.init(.approval))
        #expect(stage() == .attention)
        status.apply(.init(.stopped))
        #expect(stage() == .review)
        status.markRead()
        #expect(stage() == .review)
        #expect(stage(.accepted) == .done)
        #expect(stage(.changesRequested) == .waiting)
        status.apply(.init(.submitted))
        status.apply(.init(.turnFailed))
        #expect(stage() == .attention)
    }

    @Test func pendingPromptsRemainActionableAndCompletedTurnsAreBounded() throws {
        var status = WorkspaceAgentStatus()
        var activity = WorkspaceAgentActivity()
        func send(_ kind: WorkspaceAgentEvent.Kind, at time: TimeInterval) {
            let previous = status
            status.apply(.init(kind))
            activity.update(from: previous, to: status, uptime: time)
        }
        #expect(!activity.hasStarted)
        send(.submitted, at: 5)
        #expect(activity.hasStarted)
        send(.reply, at: 6)
        let pending = try #require(activity.pending)
        #expect(pending.phase == .reply)
        activity.markRead()
        #expect(activity.pending?.id == pending.id)
        #expect(activity.unreadCount == 1)
        #expect(activity.duration(at: 9) == 4)
        send(.answered, at: 10)
        #expect(activity.pending == nil)
        send(.stopped, at: 12)
        send(.stopped, at: 13)
        #expect(activity.duration(at: 30) == 7)
        #expect(activity.recent.count == 1)
        #expect(activity.recent.first?.unread == true)
        for index in 0..<30 {
            let start = TimeInterval(100 + index * 3)
            send(.submitted, at: start)
            send(.turnFailed, at: start + 1)
        }
        #expect(activity.duration(at: 200) == 37)
        #expect(activity.recent.count == 20)
        #expect(activity.recent.allSatisfy { $0.failed })
        activity.markRead(activity.recent[1].id)
        #expect(activity.unreadCount == 19)
        #expect(activity.recent[0].unread)
        activity.markRead()
        #expect(!activity.recent.contains { $0.unread })
    }

    @Test func terminalExitDoesNotDuplicateTheFinalReply() {
        var status = WorkspaceAgentStatus()
        var activity = WorkspaceAgentActivity()
        let start = status
        status.apply(.init(.stopped), focused: true)
        activity.update(from: start, to: status)
        let stopped = status
        status.exit(failed: false)
        activity.update(from: stopped, to: status)
        #expect(activity.recent.count == 1)
        #expect(activity.recent.first?.unread == false)
        #expect(WorkspaceTaskStage(status: status, decision: nil) == .review)
    }

    @Test func changingConversationClearsOnlyThePreviousSessionsActivity() throws {
        let first = UUID()
        let second = UUID()
        var status = WorkspaceAgentStatus()
        var activity = WorkspaceAgentActivity()
        func send(_ event: WorkspaceAgentEvent, at time: TimeInterval) {
            let previous = status
            status.apply(event)
            activity.update(from: previous, to: status, uptime: time)
        }
        send(.init(.submitted), at: 10)
        send(.init(.stopped, sessionID: first), at: 17)
        #expect(activity.duration(at: 20) == 7)
        #expect(activity.unreadCount == 1)
        send(.init(.submitted, sessionID: first), at: 22)
        send(.init(.approval, sessionID: first), at: 25)
        let compact = #"{"hook_event_name":"SessionStart","source":"compact","session_id":"\#(first)"}"#
        send(try #require(WorkspaceAgentEvent.parse(Data(compact.utf8))), at: 30)
        #expect(activity.duration(at: 32) == 17)
        #expect(activity.unreadCount == 2)
        send(.init(.started, sessionID: second), at: 35)
        #expect(!status.unread)
        #expect(activity.recent.isEmpty && activity.pending == nil)
        #expect(!activity.hasStarted)
        #expect(activity.duration(at: 38) == 0)
        send(.init(.submitted, sessionID: second), at: 40)
        #expect(activity.duration(at: 45) == 5)
    }

    @Test func anExplicitResumePinsTheConversationBeforeTheFirstHookID() {
        var status = WorkspaceAgentStatus(resuming: UUID())
        var activity = WorkspaceAgentActivity()
        let initial = status
        status.apply(.init(.submitted))
        activity.update(from: initial, to: status, uptime: 5)
        let working = status
        status.apply(.init(.started, sessionID: UUID()))
        activity.update(from: working, to: status, uptime: 15)
        #expect(!activity.hasStarted)
        #expect(activity.duration(at: 20) == 0)
    }

    @Test(arguments: [false, true])
    func failedTurnSurvivesSessionEndAndExitOnlyOnce(failedExit: Bool) {
        var status = WorkspaceAgentStatus()
        var activity = WorkspaceAgentActivity()
        for kind in [WorkspaceAgentEvent.Kind.submitted, .turnFailed, .ended] {
            let previous = status
            status.apply(.init(kind))
            activity.update(from: previous, to: status)
        }
        #expect(WorkspaceTaskStage(status: status, decision: nil) == .attention)
        activity.markRead()
        for authoritative in [false, true] {
            let previous = status
            status.exit(failed: authoritative ? failedExit : !failedExit, authoritative: authoritative)
            activity.update(from: previous, to: status)
            #expect(status.phase.finished)
            #expect(WorkspaceTaskStage(status: status, decision: nil) == .attention)
            #expect(activity.recent.map(\.phase) == [.turnFailed])
            #expect(activity.unreadCount == 0)
        }
    }

    @Test func successfulRetryReplacesTheFailedTurn() {
        let sessionID = UUID()
        var status = WorkspaceAgentStatus()
        var activity = WorkspaceAgentActivity()
        func send(_ kinds: WorkspaceAgentEvent.Kind...) {
            for kind in kinds {
                let previous = status
                status.apply(.init(kind, sessionID: sessionID))
                activity.update(from: previous, to: status)
            }
        }
        send(.submitted, .turnFailed, .started, .stopped, .ended)
        #expect(WorkspaceTaskStage(status: status, decision: nil) == .attention)
        #expect(activity.recent.map(\.phase) == [.turnFailed])
        send(.submitted, .stopped, .ended)
        let previous = status
        status.exit(failed: false)
        activity.update(from: previous, to: status)
        #expect(status.phase == .exited)
        #expect(WorkspaceTaskStage(status: status, decision: nil) == .review)
        #expect(activity.recent.map(\.phase) == [.idle, .turnFailed])
    }

    @Test func hidingOutputDisablesReviewAndUsageWithoutRemovingPrompts() {
        let sections = WorkspaceOverview.Section.allCases.filter { $0.available(hidden: true) }
        #expect(sections == [.sessions, .board, .inbox])
    }
}
