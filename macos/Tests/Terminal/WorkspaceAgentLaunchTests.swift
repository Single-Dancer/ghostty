import AppKit
import GhosttyKit
import Testing
@testable import Ghostty

struct WorkspaceAgentLaunchTests {
    @Test func codexResumePinsTheValidatedDirectory() throws {
        let command = try WorkspaceAgent.codex.command(executable: "/tmp/Example", resumeID: UUID())
        #expect(command.contains("'--cd' '.' 'resume'"))
        #expect(command.contains("PreToolUse"))
        #expect(command.contains("PreModelRequest"))
        let claude = try WorkspaceAgent.claude.command(executable: "/tmp/Example", resumeID: UUID())
        #expect(!claude.contains("'--cd'"))
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func agentOverridesInputWithoutChangingShellDefaults() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null"
        let view = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        func input() -> String? {
            config.withCValue(view: view) { $0.initial_input.map { String(cString: $0) } }
        }
        #expect(input() == nil)
        config.initialInput = "shell\r"
        #expect(input() == "shell\r")
        for tool in WorkspaceAgent.allCases {
            config.workspaceAgent = tool
            #expect(input() == "")
            config.workspaceResumeID = UUID()
            #expect(input() == "")
        }
        config.workspaceAgent = nil
        #expect(input() == "shell\r")
    }
}
