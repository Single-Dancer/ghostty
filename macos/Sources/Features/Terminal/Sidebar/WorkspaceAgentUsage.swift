import Foundation

/// Only numeric counters and the IDs required to attribute them cross the
/// socket. In particular, status line inputs include private paths and names.
struct WorkspaceUsageSample: Codable, Equatable {
    static let claudeStatusKey = "WorkspaceClaudeUsageStatusLine"

    let tool: WorkspaceAgent
    let sessionID: UUID
    let turnID: String?
    let tokens: Int?
    let costUSD: Double?

    private struct Input: Decodable {
        struct Tokens: Decodable {
            let totalTokens: Int?
            let inputTokens: Int?
            let outputTokens: Int?
        }

        struct Context: Decodable {
            let totalInputTokens: Int?
            let totalOutputTokens: Int?
        }

        struct Cost: Decodable {
            let totalCostUsd: Double?
        }

        let sessionId: UUID
        let agentId: String?
        let hookEventName: String?
        let turnId: String?
        let tokenUsage: Tokens?
        let contextWindow: Context?
        let cost: Cost?
    }

    private static func sum(_ input: Int?, _ output: Int?) -> Int? {
        guard let input, let output, input >= 0, output >= 0, input <= Int.max - output else { return nil }
        return input + output
    }

    private var valid: Bool {
        guard tokens != nil || costUSD != nil,
              tokens.map({ $0 >= 0 }) ?? true, costUSD.map({ $0.isFinite && $0 >= 0 }) ?? true else { return false }
        switch tool {
        case .codex:
            guard let turnID, costUSD == nil else { return false }
            return WorkspaceAgentEvent.isIdentifier(turnID)
        case .claude: return turnID == nil
        }
    }

    static func parse(_ data: Data, tool: WorkspaceAgent) -> Self? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let input = try? decoder.decode(Input.self, from: data), input.agentId == nil else { return nil }
        let sample: Self
        switch tool {
        case .codex:
            guard input.hookEventName == "PostModelRequest", let counts = input.tokenUsage else { return nil }
            let tokens = counts.totalTokens ?? sum(counts.inputTokens, counts.outputTokens)
            sample = Self(tool: tool, sessionID: input.sessionId, turnID: input.turnId, tokens: tokens, costUSD: nil)
        case .claude:
            guard input.hookEventName == nil else { return nil }
            let tokens = sum(input.contextWindow?.totalInputTokens, input.contextWindow?.totalOutputTokens)
            sample = Self(tool: tool, sessionID: input.sessionId, turnID: nil, tokens: tokens, costUSD: input.cost?.totalCostUsd)
        }
        return sample.valid ? sample : nil
    }

    func matches(tool: WorkspaceAgent, sessionID: UUID?, turnID: String?) -> Bool {
        valid && self.tool == tool && self.sessionID == sessionID && (tool == .claude || self.turnID == turnID)
    }

    var statusLine: String {
        var fields = [tool.rawValue]
        if let tokens { fields.append("\(tokens) context tokens") }
        if let costUSD { fields.append(String(format: "~$%.4f", costUSD)) }
        return fields.joined(separator: " · ")
    }
}

struct WorkspaceAgentUsage: Equatable {
    private(set) var tokens: Int?
    private(set) var costUSD: Double?

    // Codex sends a delta per request. Claude's status line periodically
    // repeats a snapshot of the current context and estimated session cost.
    mutating func record(_ sample: WorkspaceUsageSample) {
        switch sample.tool {
        case .codex:
            guard let count = sample.tokens, let total = WorkspaceAgentUsage.add(tokens ?? 0, count) else { return }
            tokens = total
        case .claude:
            tokens = sample.tokens
            costUSD = sample.costUSD
        }
    }

    private static func add(_ total: Int, _ count: Int) -> Int? {
        guard count >= 0, count <= Int.max - total else { return nil }
        return total + count
    }
}
