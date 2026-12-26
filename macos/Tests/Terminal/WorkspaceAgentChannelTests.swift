import AppKit
import Testing
@testable import Ghostty

struct WorkspaceAgentChannelTests {
    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func helperRequiresAnOwnedProcessTreeAndAcknowledgement() async throws {
        var events: [WorkspaceAgentChannel.Message] = []
        let channel = try WorkspaceAgentChannel { message, groups in
            guard !groups.isEmpty else { return false }
            events.append(message)
            return true
        }
        let token = channel.token
        defer { withExtendedLifetime(channel) {} }

        // Even the correct binary with the correct route is insufficient
        // when it isn't running as a descendant of this application.
        let accepted = await Task.detached {
            WorkspaceAgentChannel.deliver(.exit(0), to: token)
        }.value
        #expect(!accepted)
        #expect(events.isEmpty)

        let helper = Process()
        let executable: URL = try #require(Bundle.main.executableURL)
        helper.executableURL = executable
        helper.environment = [WorkspaceAgentHook.route: token.uuidString]
        helper.arguments = ["+workspace-exit", "41"]
        try helper.run()
        for _ in 0..<200 {
            if !helper.isRunning { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!helper.isRunning)
        #expect(helper.terminationStatus == 0)
        #expect(events == [.exit(41)])
    }
}
