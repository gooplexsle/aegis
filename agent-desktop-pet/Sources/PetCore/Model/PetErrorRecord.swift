import Foundation

public enum PetErrorSource: String, Codable, Equatable, Sendable {
    case mainAgent
    case subagent
}

public struct PetErrorRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let sessionID: String
    public let project: String
    public let source: PetErrorSource
    public let agentID: String?
    public let agentType: String?
    public let message: String
    public let occurredAt: Date

    public var agentLabel: String {
        switch source {
        case .mainAgent:
            return "主代理"
        case .subagent:
            guard let agentType, !agentType.isEmpty else { return "子代理" }
            return "子代理·\(agentType)"
        }
    }

    public var messagePreview: String {
        let singleLine = message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard singleLine.count > 120 else { return singleLine }
        return String(singleLine.prefix(120)) + "…"
    }

    public init(id: UUID, sessionID: String, project: String, source: PetErrorSource,
                agentID: String? = nil, agentType: String? = nil, message: String, occurredAt: Date) {
        self.id = id
        self.sessionID = sessionID
        self.project = project
        self.source = source
        self.agentID = agentID
        self.agentType = agentType
        self.message = message
        self.occurredAt = occurredAt
    }
}
