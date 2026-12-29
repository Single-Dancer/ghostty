import Foundation
import Testing
@testable import Ghostty

struct WorkspacePendingSignalsTests {
    private let first = Date(timeIntervalSince1970: 100)
    private let later = Date(timeIntervalSince1970: 200)

    private func event(_ json: String) throws -> WorkspaceAgentEvent {
        try #require(WorkspaceAgentEvent.parse(Data(json.utf8)))
    }

    @Test func concurrentRequestsKeepTheirOwnIdentityAndAge() throws {
        var status = WorkspaceAgentStatus()
        status.apply(.init(.submitted))
        status.apply(.init(.approval, request: "one"), date: first)
        let original = try #require(status.pendingRequests.first)
        status.apply(.init(.approval, request: "two"), date: later)
        status.apply(.init(.approval, request: "one"), date: later)
        status.markRead()
        #expect(status.pendingRequests.count == 2)
        #expect(status.pendingRequests.contains(original))
        let second = try #require(status.pendingRequests.first { $0.id != original.id })
        #expect(second.date == later)
        status.apply(.init(.completedTool, request: "one"))
        status.apply(.init(.approval, request: "one"))
        #expect(status.pendingRequests == [second])
        status.apply(.init(.completedTool, request: "two"))
        #expect(status.pendingRequests.isEmpty && status.isRunning)
    }

    @Test func codexStructuredInputAndAnIndependentApprovalResolveIndividually() throws {
        var status = WorkspaceAgentStatus()
        let question = try event(#"{"hook_event_name":"PreToolUse","turn_id":"t","tool_name":"request_user_input","tool_use_id":"q"}"#)
        status.apply(question, date: first)
        let request = try #require(status.pendingRequests.first)
        #expect(request.kind == .reply && request.isIdentified)
        status.apply(try event(#"{"hook_event_name":"PreToolUse","turn_id":"t","tool_name":"Bash","tool_use_id":"a"}"#))
        status.apply(try event(#"{"hook_event_name":"PermissionRequest","turn_id":"t","tool_name":"Bash"}"#))
        #expect(status.phase == .approval && status.pendingRequests.count == 2)
        status.apply(try event(#"{"hook_event_name":"PostToolUse","turn_id":"t","tool_name":"Bash","tool_use_id":"a"}"#))
        #expect(status.phase == .reply && status.pendingRequests == [request])
        status.apply(try event(#"{"hook_event_name":"PostToolUse","turn_id":"t","tool_name":"request_user_input","tool_use_id":"q"}"#))
        status.apply(question)
        #expect(status.isRunning && status.pendingRequests.isEmpty)
        status.apply(try event(#"{"hook_event_name":"Stop","turn_id":"t","last_assistant_message":"Done?"}"#))
        #expect(status.completedNormally && status.pendingRequests.isEmpty)
    }

    @Test func claudePermissionReminderForAQuestionIsNotAnApproval() throws {
        var status = WorkspaceAgentStatus()
        status.apply(try event(#"{"hook_event_name":"PreToolUse","prompt_id":"p","tool_name":"AskUserQuestion","tool_use_id":"q"}"#))
        status.apply(try event(#"{"hook_event_name":"PermissionRequest","prompt_id":"p","tool_name":"AskUserQuestion"}"#))
        let question = try #require(status.pendingRequests.first)
        #expect(question.kind == .reply && question.isIdentified)
        status.apply(try event(#"{"hook_event_name":"Notification","prompt_id":"p","notification_type":"permission_prompt"}"#))
        #expect(status.phase == .reply && status.pendingRequests == [question])
        status.apply(try event(#"{"hook_event_name":"PostToolUse","prompt_id":"p","tool_name":"AskUserQuestion","tool_use_id":"q"}"#))
        #expect(status.isRunning && status.pendingRequests.isEmpty)
    }

    @Test func elicitationAndItsNotificationCoalesceInEitherOrder() throws {
        let dialog = try event(#"{"hook_event_name":"Notification","notification_type":"elicitation_dialog"}"#)
        let request = try event(#"{"hook_event_name":"Elicitation","elicitation_id":"first"}"#)
        let answer = try event(#"{"hook_event_name":"ElicitationResult","elicitation_id":"first","action":"cancel"}"#)
        for events in [[dialog, request], [request, dialog]] {
            var status = WorkspaceAgentStatus()
            status.apply(events[0], date: first)
            let id = try #require(status.pendingRequests.first?.id)
            status.apply(events[1], date: later)
            #expect(status.pendingRequests.map(\.id) == [id])
            #expect(status.pendingRequests.first?.date == first)
            status.apply(try event(#"{"hook_event_name":"Elicitation","elicitation_id":"second"}"#))
            #expect(status.pendingRequests.count == 2)
            status.apply(answer)
            status.apply(request)
            #expect(status.pendingRequests.count == 1 && status.pendingRequests.first?.id != id)
        }
    }

    @Test func anonymousCallsDoNotClaimAnExactCountOrConsumeOtherTools() throws {
        var status = WorkspaceAgentStatus()
        for id in ["one", "two"] {
            status.apply(try event(#"{"hook_event_name":"PreToolUse","turn_id":"t","tool_name":"Bash","tool_use_id":"\#(id)"}"#))
        }
        status.apply(try event(#"{"hook_event_name":"PermissionRequest","turn_id":"t","tool_name":"Bash"}"#))
        let request = try #require(status.pendingRequests.first)
        #expect(!request.isIdentified)
        status.apply(try event(#"{"hook_event_name":"PostToolUse","turn_id":"t","tool_name":"Bash","tool_use_id":"one"}"#))
        #expect(status.pendingRequests == [request])
        status.apply(try event(#"{"hook_event_name":"PostToolUse","turn_id":"t","tool_name":"Bash","tool_use_id":"two"}"#))
        #expect(status.pendingRequests.isEmpty)
    }

    @Test func failuresRemainOneRequestAcrossExitAndIgnoreIsScoped() throws {
        var status = WorkspaceAgentStatus()
        status.apply(.init(.submitted))
        status.apply(.init(.turnFailed), date: first)
        let failure = try #require(status.pendingRequests.first)
        status.apply(.init(.turnFailed), date: later)
        status.apply(.init(.ended))
        status.exit(failed: true)
        #expect(status.pendingRequests == [failure])
        status.ignoreFailure(UUID())
        #expect(status.pendingRequests == [failure])
        status.ignoreFailure(failure.id)
        status.exit(failed: true, authoritative: true)
        #expect(status.pendingRequests.isEmpty && status.phase == .failed)
        #expect(!status.completedNormally)
    }

    @Test func aParallelCallCannotInheritAnUncertainPromptsSnooze() throws {
        var status = WorkspaceAgentStatus()
        let prompt = try event(#"{"hook_event_name":"PermissionRequest","turn_id":"t","tool_name":"Bash"}"#)
        for id in ["one", "two"] {
            status.apply(try event(#"{"hook_event_name":"PreToolUse","turn_id":"t","tool_name":"Bash","tool_use_id":"\#(id)"}"#))
        }
        status.apply(prompt, date: first)
        let original = try #require(status.pendingRequests.first)
        status.apply(prompt, date: later)
        let replacement = try #require(status.pendingRequests.first)
        #expect(replacement.id != original.id && replacement.date == original.date)
        #expect(!replacement.isIdentified && status.pendingRequests.count == 1)
        status.apply(prompt)
        #expect(status.pendingRequests == [replacement])
    }

    @Test func lateBatchEventsAndRedeliveriesCannotReopenResolvedCalls() throws {
        var status = WorkspaceAgentStatus()
        status.apply(.init(.approval, request: "call"))
        status.apply(.init(.completedBatch))
        status.apply(.init(.approval, request: "call"))
        #expect(status.pendingRequests.isEmpty)
        let permission = try event(#"{"hook_event_name":"PermissionRequest","turn_id":"t","tool_name":"Bash"}"#)
        status.apply(try event(#"{"hook_event_name":"PreToolUse","turn_id":"t","tool_name":"Bash","tool_use_id":"new"}"#))
        status.apply(permission, date: first)
        let id = try #require(status.pendingRequests.first?.id)
        status.apply(permission, date: later)
        #expect(status.pendingRequests.map(\.id) == [id])
        #expect(status.pendingRequests.first?.isIdentified == false)
    }

    @Test func onlyFreshAnonymousPermissionsCanBreakAnUncertainSnooze() throws {
        let notice = try event(#"{"hook_event_name":"Notification","notification_type":"permission_prompt"}"#)
        let named = try event(#"{"hook_event_name":"PermissionRequest","turn_id":"t","tool_name":"Bash"}"#)
        for permission in [named, WorkspaceAgentEvent(.approval)] {
            var status = WorkspaceAgentStatus()
            status.apply(permission, date: first)
            let original = try #require(status.pendingRequests.first)
            status.apply(permission)
            status.apply(notice, isSnoozed: { $0 == original.id })
            #expect(status.pendingRequests == [original])
            status.apply(permission, date: later, isSnoozed: { $0 == original.id })
            let renewed = try #require(status.pendingRequests.first)
            #expect(renewed.id != original.id && !renewed.isIdentified && renewed.date == later)
            status.apply(permission, isSnoozed: { $0 == original.id })
            #expect(status.pendingRequests == [renewed])
        }
        var exact = WorkspaceAgentStatus()
        let identified = WorkspaceAgentEvent(.approval, request: "call")
        exact.apply(identified)
        let live = exact.pendingRequests
        exact.apply(identified, isSnoozed: { _ in true })
        #expect(exact.pendingRequests == live)
    }

    @Test func interruptedOrSupersededTurnsCannotReuseRequestIdentity() throws {
        var status = WorkspaceAgentStatus()
        let firstSubmit = try event(#"{"hook_event_name":"UserPromptSubmit","turn_id":"one"}"#)
        status.apply(firstSubmit)
        status.apply(.init(.approval, request: "x"))
        let original = try #require(status.pendingRequests.first)
        status.apply(.init(.interrupted))
        status.apply(try event(#"{"hook_event_name":"PermissionRequest","tool_use_id":"x","turn_id":"one"}"#))
        #expect(status.pendingRequests.isEmpty)
        status.apply(try event(#"{"hook_event_name":"UserPromptSubmit","turn_id":"two"}"#))
        status.apply(.init(.turnFailed))
        status.apply(try event(#"{"hook_event_name":"UserPromptSubmit","turn_id":"three"}"#))
        status.apply(.init(.approval, request: "x"))
        let current = try #require(status.pendingRequests.first)
        #expect(current.id != original.id)
        status.apply(firstSubmit)
        #expect(status.pendingRequests == [current])
    }

    @Test func aLateFailureRequiresAMatchingUnfinishedTurn() throws {
        let sessionID = UUID()
        let start = try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"\#(sessionID)","prompt_id":"p"}"#)
        let failure = try event(#"{"hook_event_name":"StopFailure","session_id":"\#(sessionID)","prompt_id":"p"}"#)
        var status = WorkspaceAgentStatus()
        status.apply(start)
        status.exit(failed: false)
        status.apply(failure)
        #expect(status.pendingRequests.map(\.kind) == [.failure])
        var crash = WorkspaceAgentStatus()
        crash.apply(start)
        crash.exit(failed: true)
        let original = crash.pendingRequests
        crash.apply(failure)
        crash.exit(failed: false, authoritative: true)
        #expect(crash.pendingRequests == original && crash.phase == .failed)
        var success = WorkspaceAgentStatus()
        success.apply(start)
        success.apply(.init(.stopped))
        success.exit(failed: false)
        success.apply(failure)
        #expect(success.pendingRequests.isEmpty && success.completedNormally)
    }
}
