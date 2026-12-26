import Foundation
import Testing
@testable import Ghostty

struct WorkspaceAgentTests {
    @Test func duplicateStopAfterReadingDoesNotReopenUnread() {
        var status = WorkspaceAgentStatus()
        status.apply(.init(.submitted))
        status.apply(.init(.stopped))
        status.markRead()
        status.apply(.init(.stopped))
        #expect(!status.unread)
        status.apply(.init(.submitted))
        status.apply(.init(.stopped))
        #expect(status.unread)
    }

    @Test func permissionSurvivesFocusAndUnrelatedToolCompletions() {
        var status = WorkspaceAgentStatus()
        #expect(status.phase == .unknown)
        status.apply(.init(.started))
        status.apply(.init(.submitted))
        #expect(status.phase == .running)
        status.apply(.init(.approval, request: "call_1"))
        status.apply(.init(.approval, request: "call_1"))
        status.apply(.init(.completedTool, request: "call_other"))
        status.markRead()
        #expect(status.phase == .approval)
        status.apply(.init(.completedTool, request: "call_1"))
        #expect(status.phase == .running)
        status.apply(.init(.stopped), focused: false)
        #expect(status.phase == .idle && status.unread)
        status.markRead()
        #expect(!status.unread)
    }

    @Test func interruptionAndExitClearAttentionAndLateSignalsCannotResurrectTheProcess() {
        var status = WorkspaceAgentStatus()
        status.apply(.init(.reply))
        #expect(status.phase.needsResponse)
        status.apply(.init(.interrupted))
        #expect(status.phase == .idle && !status.unread)
        status.apply(.init(.stopped), focused: true)
        #expect(!status.unread)
        status.apply(.init(.ended))
        #expect(status.phase == .unknown)
        status.exit(failed: true)
        status.exit(failed: false) // login(1) may report success even on error.
        status.apply(.init(.approval))
        #expect(status.phase == .failed)
        #expect(!status.phase.needsResponse && !status.unread)
    }

    @Test func hookAcceptsOnlyTopLevelStructuredEvents() throws {
        func parse(_ json: String) -> WorkspaceAgentEvent? {
            WorkspaceAgentEvent.parse(Data(json.utf8))
        }
        let request = try #require(parse("""
        {"hook_event_name":"PermissionRequest","tool_use_id":"call_x","tool_input":{"command":"private"}}
        """))
        #expect(request.kind == .approval)
        #expect(request.request == "call_x")
        #expect(parse(#"{"hook_event_name":"Stop","agent_id":"child"}"#) == nil)
        #expect(parse(#"{"hook_event_name":"Notification","notification_type":"idle_prompt"}"#) == nil)
        #expect(parse(#"{"hook_event_name":"Notification","notification_type":"elicitation_dialog"}"#)?.kind == .reply)
        #expect(parse(#"{"hook_event_name":"Elicitation"}"#)?.kind == .reply)
        #expect(parse(#"{"hook_event_name":"ElicitationResult"}"#)?.kind == .answered)
        #expect(parse(#"{"hook_event_name":"Stop","last_assistant_message":"approve?"}"#)?.kind == .stopped)
        #expect(parse("approve?") == nil)
        #expect(parse(#"{"hook_event_name":"Unrecognized"}"#) == nil)
    }

    @Test func concurrentRequestsAreClearedIndividually() {
        var status = WorkspaceAgentStatus()
        status.apply(.init(.approval, request: "1"))
        status.apply(.init(.approval, request: "2"))
        status.apply(.init(.completedTool, request: "2"))
        #expect(status.phase == .approval)
        status.apply(.init(.reply))
        status.apply(.init(.completedTool, request: "1"))
        #expect(status.phase == .reply)
        status.apply(.init(.answered))
        #expect(status.phase == .running)
    }

    @Test func anonymousPermissionWaitsForBatchCompletion() throws {
        var status = WorkspaceAgentStatus()
        status.apply(try event(#"{"hook_event_name":"PermissionRequest","tool_name":"Write"}"#))
        status.apply(try event(#"{"hook_event_name":"PostToolUse","tool_use_id":"other"}"#))
        #expect(status.phase == .approval)
        let batch = try event(#"{"hook_event_name":"PostToolBatch","tool_calls":[]}"#)
        status.apply(batch)
        #expect(status.phase == .running)
        status.apply(.init(.reply))
        status.apply(batch)
        #expect(status.phase == .reply)
    }

    private func event(_ json: String) throws -> WorkspaceAgentEvent {
        try #require(WorkspaceAgentEvent.parse(Data(json.utf8)))
    }

    @Test func codexMatchesAnonymousApprovalsToTheirToolAndTurn() throws {
        var status = WorkspaceAgentStatus()
        let done = try event(#"{"hook_event_name":"PostToolUse","turn_id":"one","tool_name":"Bash","tool_use_id":"call_1"}"#)
        status.apply(try event(#"{"hook_event_name":"UserPromptSubmit","turn_id":"one"}"#))
        status.apply(try event(#"{"hook_event_name":"PermissionRequest","turn_id":"one","tool_name":"Bash"}"#))
        status.apply(try event(#"{"hook_event_name":"PostToolUse","turn_id":"one","tool_name":"apply_patch","tool_use_id":"other"}"#))
        #expect(status.phase == .approval)
        status.apply(done)
        #expect(status.phase == .running)

        let stop = try event(#"{"hook_event_name":"Stop","turn_id":"one"}"#)
        status.apply(stop)
        status.apply(done)
        #expect(status.phase == .idle && status.unread)
        status.markRead()
        status.apply(try event(#"{"hook_event_name":"UserPromptSubmit","turn_id":"two"}"#))
        status.apply(try event(#"{"hook_event_name":"PermissionRequest","turn_id":"two","tool_name":"Bash"}"#))
        status.apply(done)
        status.apply(stop)
        #expect(status.phase == .approval && !status.unread)
        status.apply(try event(#"{"hook_event_name":"PreModelRequest","turn_id":"two"}"#))
        #expect(status.phase == .running)
    }

    @Test func codexDoesNotGuessWhichParallelCallNeededApproval() throws {
        var status = WorkspaceAgentStatus()
        for id in ["first", "second"] {
            status.apply(try event(#"{"hook_event_name":"PreToolUse","turn_id":"one","tool_name":"Bash","tool_use_id":"\#(id)"}"#))
        }
        status.apply(try event(#"{"hook_event_name":"PermissionRequest","turn_id":"one","tool_name":"Bash"}"#))
        status.apply(try event(#"{"hook_event_name":"PermissionRequest","turn_id":"one","tool_name":"apply_patch"}"#))
        let first = try event(#"{"hook_event_name":"PostToolUse","turn_id":"one","tool_name":"Bash","tool_use_id":"first"}"#)
        status.apply(first)
        status.apply(first)
        status.apply(try event(#"{"hook_event_name":"PostToolUse","turn_id":"one","tool_name":"apply_patch","tool_use_id":"edit"}"#))
        #expect(status.phase == .approval)
        status.apply(try event(#"{"hook_event_name":"PostToolUse","turn_id":"one","tool_name":"Bash","tool_use_id":"second"}"#))
        #expect(status.phase == .running)
    }

    @Test(arguments: [true, false])
    func codexCountsUnmatchedRequestsWhenPreToolUseIsMissing(firstStart: Bool) throws {
        let permission = try event(#"{"hook_event_name":"PermissionRequest","turn_id":"one","tool_name":"Bash"}"#)
        let first = try event(#"{"hook_event_name":"PostToolUse","turn_id":"one","tool_name":"Bash","tool_use_id":"first"}"#)
        var status = WorkspaceAgentStatus()
        if firstStart {
            status.apply(try event(#"{"hook_event_name":"PreToolUse","turn_id":"one","tool_name":"Bash","tool_use_id":"first"}"#))
        }
        status.apply(permission)
        status.apply(permission)
        status.apply(first)
        status.apply(first)
        #expect(status.phase == .approval)
        status.apply(try event(#"{"hook_event_name":"PostToolUse","turn_id":"one","tool_name":"Bash","tool_use_id":"second"}"#))
        #expect(status.phase == .running)
    }

    @Test func onlyTheCurrentTurnCanConfirmHistoryAfterExit() throws {
        let previous = try event(#"{"hook_event_name":"UserPromptSubmit","turn_id":"one"}"#)
        let currentStop = try event(#"{"hook_event_name":"Stop","turn_id":"two"}"#)
        var status = WorkspaceAgentStatus()
        status.apply(previous)
        status.apply(try event(#"{"hook_event_name":"UserPromptSubmit","turn_id":"two"}"#))
        #expect(!status.acceptsTurn(previous))
        status.exit(failed: false)
        #expect(!status.acceptsTurn(try event(#"{"hook_event_name":"Stop","turn_id":"one"}"#)))
        #expect(status.acceptsTurn(currentStop))
        status.apply(currentStop)
        #expect(status.phase == .exited && !status.unread)
    }

    @Test func claudeNetworkPermissionNoticeIsAlsoAFallbackForOrdinaryPrompts() throws {
        let prompt = try event(#"{"hook_event_name":"Notification","notification_type":"permission_prompt"}"#)
        var status = WorkspaceAgentStatus()
        status.apply(prompt)
        #expect(status.phase == .approval)
        status.apply(.init(.completedBatch))
        #expect(status.phase == .running)
        status.apply(.init(.approval, request: "call_1"))
        status.apply(prompt)
        status.apply(.init(.completedTool, request: "call_1"))
        #expect(status.phase == .running)
        status.apply(prompt)
        status.apply(.init(.approval, request: "call_2"))
        status.apply(.init(.completedTool, request: "call_2"))
        #expect(status.phase == .running)
        status.apply(prompt)
        status.apply(.init(.interrupted))
        #expect(status.phase == .idle)
    }

    @Test func permissionDoesNotConsumeAnUnansweredQuestion() {
        var status = WorkspaceAgentStatus()
        status.apply(.init(.reply))
        status.apply(.init(.approval, request: "call_1"))
        #expect(status.phase == .approval)
        status.apply(.init(.completedTool, request: "call_1"))
        #expect(status.phase == .reply)
        status.apply(.init(.answered))
        #expect(status.phase == .running)
    }

    @Test func claudeBatchResolvesAutoAnsweredElicitationOnlyInTheSamePrompt() throws {
        var status = WorkspaceAgentStatus()
        status.apply(try event(#"{"hook_event_name":"Elicitation","mcp_server_name":"fs","prompt_id":"one"}"#))
        status.apply(try event(#"{"hook_event_name":"PostToolUse","tool_name":"Read","tool_use_id":"other","prompt_id":"one"}"#))
        status.apply(try event(#"{"hook_event_name":"PostToolBatch","prompt_id":"previous"}"#))
        #expect(status.phase == .reply)
        status.apply(try event(#"{"hook_event_name":"PostToolBatch","prompt_id":"one"}"#))
        #expect(status.phase == .running)
    }

    @Test func compactStartDoesNotResetWorkInProgress() throws {
        var status = WorkspaceAgentStatus()
        let compact = try event(#"{"hook_event_name":"SessionStart","source":"compact"}"#)
        status.apply(.init(.submitted))
        status.apply(compact)
        #expect(status.phase == .running)
        status.apply(.init(.approval))
        status.apply(compact)
        #expect(status.phase == .approval)
    }

    @Test func authoritativeExitWinsInEitherOrderWithoutReopeningTheSession() {
        for cliFirst in [true, false] {
            for cliFailed in [true, false] {
                var status = WorkspaceAgentStatus()
                if !cliFirst { status.exit(failed: !cliFailed) }
                status.exit(failed: cliFailed, authoritative: true)
                status.exit(failed: !cliFailed)
                status.exit(failed: !cliFailed, authoritative: true)
                status.apply(.init(.submitted))
                status.apply(.init(.stopped))
                #expect(status.phase == (cliFailed ? .failed : .exited))
                #expect(!status.unread)
            }
        }
    }

    @Test func onlyBoundedMetadataCrossesTheHookBoundary() throws {
        let input = try event("""
        {"hook_event_name":"PostToolUse","turn_id":"one","tool_name":"Bash","tool_use_id":"call_1",
         "prompt":"private","tool_input":{"command":"private"},"transcript_path":"/private/path"}
        """)
        let payload = try JSONEncoder().encode(input)
        let serialized = try #require(String(data: payload, encoding: .utf8))
        #expect(!serialized.contains("private"))
        #expect(try JSONDecoder().decode(WorkspaceAgentEvent.self, from: payload) == input)
        let invalid = String(repeating: "x", count: 129)
        let json = #"{"hook_event_name":"PermissionRequest","turn_id":"one","tool_name":"\#(invalid)"}"#
        #expect(WorkspaceAgentEvent.parse(Data(json.utf8)) == nil)
        let forged = #"{"kind":"approval","request":"\#(invalid)","hasHistory":false}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(WorkspaceAgentEvent.self, from: Data(forged.utf8))
        }
    }

    @Test func launchCommandsAreScopedAndKeepShellArgumentsLiteral() throws {
        let binary = "/Applications/Owner's Workspace.app/Contents/MacOS/ghostty"
        for agent in WorkspaceAgent.allCases {
            let command = try agent.command(executable: binary)
            #expect(command.hasPrefix("/bin/zsh "))
            #expect(command.contains("+workspace-exit"))
            #expect(!command.contains("--dangerously"))
            #expect(!command.contains("initial_input"))
            #expect(command.contains("PermissionRequest"))
            #expect(command.contains("PostToolBatch") == (agent == .claude))
            #expect(command.contains("PreToolUse") == (agent == .codex))
            #expect(command.contains("PreModelRequest") == (agent == .codex))
            #expect(command.contains("UserPromptSubmit"))
            #expect(command.contains("Stop"))
            #expect(command.contains(agent == .codex ? "--no-daemon" : "--settings"))
            #expect(command.contains(#""$GHOSTTY_WORKSPACE_DIRECTORY""#))
            #expect(!command.contains(binary))
        }
    }

    @Test @MainActor func rejectsDirectoriesOutsideProjectIncludingSymlinkEscapes() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = root.appendingPathComponent("app")
        let other = root.appendingPathComponent("app-two")
        try files.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: other, withIntermediateDirectories: true)
        let link = project.appendingPathComponent("link")
        try files.createSymbolicLink(at: link, withDestinationURL: other)
        let workspace = WorkspaceProject(id: UUID(), directory: project, name: "app")
        #expect(try workspace.sessionDirectory(nil) == WorkspaceCatalog.checkedDirectory(project))
        #expect(throws: WorkspaceLaunchError.outsideProject) { try workspace.sessionDirectory(other) }
        #expect(throws: WorkspaceLaunchError.outsideProject) { try workspace.sessionDirectory(link) }
    }
}
