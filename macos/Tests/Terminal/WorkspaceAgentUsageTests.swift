import Foundation
import Testing
@testable import Ghostty

struct WorkspaceAgentUsageTests {
    private let session = UUID()

    private func parse(_ fields: String, tool: WorkspaceAgent = .codex) -> WorkspaceUsageSample? {
        let payload = """
        {"session_id":"\(session)","transcript_path":"private","model":{"id":"private"},\(fields)}
        """
        return WorkspaceUsageSample.parse(Data(payload.utf8), tool: tool)
    }

    @Test func codexCountsEachModelAttemptWithoutRecountingCachedInput() throws {
        let sample = try #require(parse("""
        "hook_event_name":"PostModelRequest","turn_id":"one",
        "token_usage":{"total_tokens":60,"input_tokens":50,"cached_input_tokens":15,"output_tokens":10}
        """))
        #expect(sample.matches(tool: .codex, sessionID: session, turnID: "one"))
        #expect(!sample.matches(tool: .codex, sessionID: UUID(), turnID: "one"))
        #expect(!sample.matches(tool: .codex, sessionID: session, turnID: "two"))
        #expect(!sample.matches(tool: .claude, sessionID: session, turnID: "one"))
        let encoded = try JSONEncoder().encode(WorkspaceAgentChannel.Message.usage(sample))
        let text = try #require(String(data: encoded, encoding: .utf8))
        #expect(!text.contains("private"))
        #expect(try JSONDecoder().decode(WorkspaceAgentChannel.Message.self, from: encoded) == .usage(sample))
        var usage = WorkspaceAgentUsage()
        usage.record(sample)
        let next = try #require(parse("""
        "hook_event_name":"PostModelRequest","turn_id":"one","token_usage":{"input_tokens":18,"output_tokens":2}
        """))
        usage.record(next)
        #expect(usage.tokens == 80)
        #expect(usage.costUSD == nil)
    }

    @Test func claudeReportsSnapshotsAndNeverOverridesTheStatusLineByDefault() throws {
        let sample = try #require(parse("""
        "context_window":{"total_input_tokens":300,"total_output_tokens":200},"cost":{"total_cost_usd":0.125}
        """, tool: .claude))
        var usage = WorkspaceAgentUsage()
        usage.record(sample)
        usage.record(sample)
        #expect(usage.tokens == 500)
        #expect(usage.costUSD == 0.125)
        #expect(!sample.statusLine.contains("private"))
        let next = try #require(parse(#""context_window":{"total_input_tokens":4,"total_output_tokens":1}"#, tool: .claude))
        usage.record(next)
        #expect(usage.tokens == 5)
        #expect(usage.costUSD == nil)
        let path = "/Applications/Test App's/ghostty"
        let normal = try WorkspaceAgent.claude.command(executable: path, claudeStatusLine: false)
        let optedIn = try WorkspaceAgent.claude.command(executable: path, claudeStatusLine: true)
        #expect(!normal.contains("statusLine"))
        #expect(optedIn.contains("statusLine") && optedIn.contains("+workspace-usage"))
        let codex = try WorkspaceAgent.codex.command(executable: path, claudeStatusLine: true)
        #expect(!codex.contains("statusLine"))
        #expect(codex.contains("PostModelRequest"))
    }

    @Test func malformedOrAbsentCountersAreNeverReportedAsZero() {
        let prefix = #""hook_event_name":"PostModelRequest","turn_id":"one","token_usage":"#
        #expect(parse(prefix + "null") == nil)
        #expect(parse(prefix + #"{"total_tokens":-1}"#) == nil)
        #expect(parse(prefix + #"{"total_tokens":123},"agent_id":"another""#) == nil)
        #expect(parse(prefix + #"{"input_tokens":9223372036854775807,"output_tokens":1}"#) == nil)
        #expect(parse(#""cost":{"total_cost_usd":-20}"#, tool: .claude) == nil)
    }
}
