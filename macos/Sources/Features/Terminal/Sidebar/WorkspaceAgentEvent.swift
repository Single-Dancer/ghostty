import Foundation

/// The only data allowed across the CLI hook boundary. No prompt, output,
/// command, transcript path or approval decision belongs in this message.
struct WorkspaceAgentEvent: Equatable, Codable {
    enum Kind: String, Codable {
        case started, submitted, approval, reply, answered, startedTool, completedTool, completedBatch
        case modelRequest, stopped, interrupted, ended, turnFailed

        var checksHistory: Bool {
            switch self {
            case .submitted, .stopped, .turnFailed, .interrupted, .ended: return true
            default: return false
            }
        }
    }

    enum Source: String, Codable {
        case startup, resume, clear, compact, fork
        case notification, elicitation, tool
    }

    let kind: Kind
    let request: String?
    let sessionID: UUID?
    let hasHistory: Bool
    private(set) var turnID: String?
    private(set) var toolName: String?
    private(set) var source: Source?

    init(_ kind: Kind, request: String? = nil, sessionID: UUID? = nil, hasHistory: Bool = false) {
        self.kind = kind
        self.request = request
        self.sessionID = sessionID
        self.hasHistory = hasHistory
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        kind = try fields.decode(Kind.self, forKey: .kind)
        request = try fields.decodeIfPresent(String.self, forKey: .request)
        sessionID = try fields.decodeIfPresent(UUID.self, forKey: .sessionID)
        hasHistory = try fields.decode(Bool.self, forKey: .hasHistory)
        turnID = try fields.decodeIfPresent(String.self, forKey: .turnID)
        toolName = try fields.decodeIfPresent(String.self, forKey: .toolName)
        source = try fields.decodeIfPresent(Source.self, forKey: .source)
        guard isValid else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Invalid workspace event metadata"
            ))
        }
    }

    private var isValid: Bool {
        guard !hasHistory || (kind.checksHistory && sessionID != nil) else { return false }
        guard toolName == nil || turnID != nil else { return false }
        return [request, turnID, toolName].compactMap { $0 }.allSatisfy(Self.isIdentifier)
    }

    static func isIdentifier(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "_-.:".contains($0))
        }
    }

    private struct Input: Decodable {
        let hookEventName: String
        let agentId: String?
        let toolUseId: String?
        let toolName: String?
        let turnId: String?
        let promptId: String?
        let source: String?
        let elicitationId: String?
        let notificationType: String?
        let sessionId: String?
        let transcriptPath: String?

        // Check metadata in the helper, never read a transcript or send its path
        // across the hook boundary. Claude may create it only at Stop.
        func hasHistory(for id: UUID) -> Bool {
            guard let path = transcriptPath, path.hasPrefix("/"), !path.contains("\0") else { return false }
            let name = (path as NSString).lastPathComponent.lowercased()
            let suffix = id.uuidString.lowercased() + ".jsonl"
            guard name == suffix || (name.hasPrefix("rollout-") && name.hasSuffix("-" + suffix)),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { return false }
            return ((attributes[.size] as? NSNumber)?.intValue ?? 0) > 0
        }
    }

    static func parse(_ data: Data) -> Self? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let input = try? decoder.decode(Input.self, from: data), input.agentId == nil else { return nil }
        let sessionID = input.sessionId.flatMap(UUID.init(uuidString:))
        func event(_ kind: Kind, request: String? = nil, source: Source? = nil) -> Self? {
            var result = Self(
                kind, request: request, sessionID: sessionID,
                hasHistory: kind.checksHistory && sessionID.map(input.hasHistory) == true
            )
            result.turnID = input.turnId ?? input.promptId
            result.source = source
            // Both CLIs omit the call ID from permission prompts. Carry the
            // tool name only for correlation inside the current turn.
            if result.turnID != nil, [.startedTool, .completedTool, .approval].contains(kind) || source == .tool {
                result.toolName = input.toolName
            }
            return result.isValid ? result : nil
        }

        switch input.hookEventName {
        case "SessionStart": return event(.started, source: input.source.flatMap(Source.init(rawValue:)))
        case "UserPromptSubmit": return event(.submitted)
        case "PreModelRequest" where input.turnId != nil: return event(.modelRequest)
        case "PreToolUse" where input.turnId != nil && input.toolName == "request_user_input":
            return event(.reply, request: input.toolUseId, source: .tool)
        case "PreToolUse" where input.turnId != nil || input.promptId != nil:
            return event(.startedTool, request: input.toolUseId)
        case "PermissionRequest" where input.toolName == "AskUserQuestion":
            return event(.reply, request: input.toolUseId, source: .tool)
        case "PermissionRequest": return event(.approval, request: input.toolUseId)
        case "PostToolUse", "PostToolUseFailure", "PermissionDenied":
            return event(.completedTool, request: input.toolUseId)
        case "PostToolBatch": return event(.completedBatch)
        case "Notification" where input.notificationType == "permission_prompt":
            return event(.approval, source: .notification)
        case "Notification" where ["elicitation_dialog", "elicitation_url_dialog"].contains(input.notificationType):
            return event(.reply, source: .notification)
        case "Elicitation": return event(.reply, request: input.elicitationId, source: .elicitation)
        case "ElicitationResult": return event(.answered, request: input.elicitationId)
        case "Stop": return event(.stopped)
        case "StopFailure": return event(.turnFailed)
        case "Interrupt": return event(.interrupted)
        case "SessionEnd": return event(.ended)
        default: return nil
        }
    }
}

/// SessionStart reserves an ID before the CLI necessarily has a transcript.
/// Explicit resumes already refer to a saved conversation.
struct WorkspaceAgentHistory {
    private(set) var sessionID: UUID?
    private(set) var resumableID: UUID?
    private(set) var hasTurn = false

    init(resuming id: UUID? = nil) {
        sessionID = id
        resumableID = id
    }

    @discardableResult
    mutating func observe(_ event: WorkspaceAgentEvent, receivedStop: Bool) -> UUID? {
        guard let id = event.sessionID else { return nil }
        if id != sessionID {
            sessionID = id
            resumableID = nil
            hasTurn = false
        }
        if event.kind == .started && event.source != .compact { hasTurn = false }
        // Stop may be redelivered after the transcript becomes available.
        // Only the first Stop can establish a turn without a submission.
        if event.kind == .submitted || (event.kind == .stopped && !receivedStop) { hasTurn = true }
        guard hasTurn, event.hasHistory else { return nil }
        resumableID = id
        return id
    }

    mutating func recorded(_ event: WorkspaceAgentEvent) {
        if event.kind != .submitted { hasTurn = false }
    }
}
