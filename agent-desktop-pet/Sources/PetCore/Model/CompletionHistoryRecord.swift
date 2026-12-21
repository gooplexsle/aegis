import Foundation

public struct CompletionHistoryRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let sessionID: String
    public let project: String
    public let completedAt: Date

    public init(id: UUID = UUID(), sessionID: String, project: String, completedAt: Date) {
        self.id = id
        self.sessionID = sessionID
        self.project = project
        self.completedAt = completedAt
    }
}
