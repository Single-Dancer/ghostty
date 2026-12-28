import Foundation
import Testing
@testable import Ghostty

@Suite
struct WorkspaceCommandLifecycleTests {
    @Test
    func commandStateTransitionsTrackRunningFailureAndRead() {
        var state = SurfaceCommandState()
        let start = Date(timeIntervalSince1970: 1_000)

        state.markStarted(at: start)
        #expect(state.isRunning)
        #expect(state.startedAt == start)
        #expect(state.failedExitCode == nil)
        #expect(!state.hasUnreadFailure)

        state.markFinished(
            exitCode: 2,
            duration: .seconds(12),
            focused: false,
            at: start.addingTimeInterval(12)
        )
        #expect(!state.isRunning)
        #expect(state.startedAt == nil)
        #expect(state.lastExitCode == 2)
        #expect(state.failedExitCode == 2)
        #expect(state.hasUnreadFailure)

        state.markRead()
        #expect(!state.hasUnreadFailure)
        #expect(state.failedExitCode == 2)

        // Reset (prompt return without command_finished) stops running without clobbering history.
        state.markStarted(at: start.addingTimeInterval(20))
        state.markReset()
        #expect(!state.isRunning)
        #expect(state.startedAt == nil)
        #expect(state.failedExitCode == 2)

        // Successful command clears failure state.
        state.markFinished(
            exitCode: 0,
            duration: .milliseconds(400),
            focused: false,
            at: start.addingTimeInterval(25)
        )
        #expect(state.failedExitCode == nil)
        #expect(!state.hasUnreadFailure)
    }

    @Test
    func compactElapsedAndDurationFormatting() {
        #expect(SurfaceCommandState.compactElapsed(seconds: 0) == "0s")
        #expect(SurfaceCommandState.compactElapsed(seconds: 45) == "45s")
        #expect(SurfaceCommandState.compactElapsed(seconds: 65) == "1m05s")
        #expect(SurfaceCommandState.compactElapsed(seconds: 3_661) == "1h01m")
        #expect(SurfaceCommandState.compactDuration(.milliseconds(350)) == "<1s")
        #expect(SurfaceCommandState.compactDuration(.seconds(75)) == "1m15s")
    }

    @Test
    func commandBlockContextBuildsHeaderAndTruncatesTailSafely() {
        let block = WorkspaceCommandBlock(
            command: "zig build test",
            output: String(repeating: "前缀你好", count: 50) + "ERROR: boom"
        )
        #expect(block.clipboardText == block.output)

        let context = block.agentContext(
            cwd: "/tmp/project",
            exitCode: 1,
            duration: .seconds(9),
            maxBytes: 140
        )
        #expect(context.utf8.count <= 140)
        #expect(context.contains("Command: zig build test"))
        #expect(context.contains("Exit Code: 1 (9s)"))
        #expect(context.hasSuffix("ERROR: boom"))
        #expect(!context.contains("\0"))
    }

    @Test
    func commandBlockClipboardFallsBackToCommandWhenOutputEmpty() {
        let block = WorkspaceCommandBlock(command: "false", output: "")
        #expect(block.clipboardText == "false")
    }

    @Test
    func onlyWorkspaceModePermitsAgentDispatch() {
        #expect(!TerminalSidebarMode.light.canDispatchAgentTasks)
        #expect(TerminalSidebarMode.workspace.canDispatchAgentTasks)
    }

    @Test
    func runningAndResetCommandsNeverInheritEarlierDiagnostics() {
        let block = WorkspaceCommandBlock(command: "tail -f demo.log", output: "running")
        var state = SurfaceCommandState()
        state.markFinished(exitCode: 2, duration: .seconds(19), focused: false)
        let failed = block.handoff(state: state, cwd: nil, checkout: nil)
        #expect(failed.context.contains("Exit Code: 2 (19s)"))
        state.markStarted()
        let active = block.handoff(state: state, cwd: nil, checkout: nil)
        #expect(active.context == "Command: tail -f demo.log\n\nOutput:\nrunning")
        #expect(active.draft.name == block.defaultAgentDraft(exitCode: nil).name)
        #expect(active.draft.instruction == block.defaultAgentDraft(exitCode: nil).instruction)
        state.markReset()
        #expect(block.handoff(state: state, cwd: nil, checkout: nil).context == active.context)
        state.markFinished(exitCode: 0, duration: .seconds(3), focused: true)
        #expect(block.handoff(state: state, cwd: nil, checkout: nil).context.contains("Exit Code: 0 (3s)"))
    }
}
