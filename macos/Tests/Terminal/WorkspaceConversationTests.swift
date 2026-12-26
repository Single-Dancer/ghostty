import Foundation
import Testing
@testable import Ghostty

struct WorkspaceConversationTests {
    @Test func resumeUsesOnlyTheSelectedConversation() throws {
        let sessionID = UUID()
        for agent in WorkspaceAgent.allCases {
            let command = try agent.command(executable: "/Users/QA Files/app", resumeID: sessionID)
            let action = agent == .codex ? "resume" : "--resume"
            #expect(command.hasSuffix("'\(action)' '\(sessionID.uuidString.lowercased())'"))
            #expect(!command.contains("--last"))
            #expect(!command.contains("--continue"))
            #expect(command.contains("+workspace-event"))
        }
    }

    @Test func hookRejectsUntrustedIdentifiersAndMissingHistory() throws {
        let id = UUID()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).jsonl")
        func parse(_ value: String) throws -> WorkspaceAgentEvent {
            let json = try JSONSerialization.data(withJSONObject: [
                "hook_event_name": "Stop", "session_id": value, "transcript_path": file.path,
            ])
            return try #require(WorkspaceAgentEvent.parse(json))
        }
        #expect(try !parse(id.uuidString).hasHistory)
        try Data("saved".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let event = try parse(id.uuidString)
        #expect(event.sessionID == id)
        #expect(event.hasHistory)
        #expect(try !parse(UUID().uuidString).hasHistory)
        #expect(try parse("--last").sessionID == nil)
        #expect(try parse("$(echo invalid)").sessionID == nil)
    }

    @MainActor
    @Test func sameDirectoryKeepsSeparateConversationsAcrossRestartsAndRelocation() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(URL(fileURLWithPath: "/tmp"))
        let first = UUID()
        let second = UUID()
        for id in [first, second, first] {
            catalog.recordConversation(id, tool: .codex, title: "审查", projectID: project.id, directory: project.directory)
        }
        let restarted = WorkspaceCatalog(defaults: defaults)
        let recent = try #require(restarted.projects.first?.conversations)
        #expect(recent.map(\.sessionID) == [first, second])
        try restarted.relocate(project.id, to: URL(fileURLWithPath: "/Users"))
        let moved = try #require(restarted.projects.first)
        #expect(try recent[0].directory(in: moved).path == "/Users")
        let outside = URL(fileURLWithPath: "/Applications")
        restarted.recordConversation(UUID(), tool: .claude, title: nil, projectID: moved.id, directory: outside)
        #expect(restarted.projects.first?.conversations == recent)
    }

    @Test func overviewPaginatesAndNeverExposesHiddenTerminalContents() {
        var reads = 0
        let text = WorkspaceOverview.preview(hidden: true) {
            reads += 1
            return "sensitive"
        }
        #expect(text.isEmpty && reads == 0)
        #expect(WorkspaceOverview.preview(hidden: false) { "first\nsecond\n\n" } == "first\nsecond")
        #expect(WorkspaceOverview.page(1, of: Array(0..<9)) == [4, 5, 6, 7])
        #expect(WorkspaceOverview.page(4, of: Array(0..<6)) == [4, 5])
        #expect(WorkspaceOverview.page(1, of: [Int]()).isEmpty)
    }

    @Test func filtersKeepUnreadSeparateFromPending() {
        var status = WorkspaceAgentStatus()
        status.apply(.init(.stopped))
        #expect(WorkspaceOverview.Filter.unread.matches(status))
        #expect(!WorkspaceOverview.Filter.pending.matches(status))
        status.apply(.init(.approval))
        #expect(WorkspaceOverview.Filter.pending.matches(status))
        #expect(WorkspaceOverview.Filter.unread.matches(status))
        status.apply(.init(.reply))
        #expect(WorkspaceOverview.Filter.pending.matches(status))
        status.apply(.init(.interrupted))
        #expect(!WorkspaceOverview.Filter.pending.matches(status))
    }
}
