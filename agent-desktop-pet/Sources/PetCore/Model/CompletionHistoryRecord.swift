import Foundation

public struct CompletionHistoryRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let sessionID: String
    public let project: String
    public let title: String?
    public let completedAt: Date

    public init(id: UUID = UUID(), sessionID: String, project: String, completedAt: Date, title: String? = nil) {
        self.id = id
        self.sessionID = sessionID
        self.project = project
        self.title = title
        self.completedAt = completedAt
    }
}
