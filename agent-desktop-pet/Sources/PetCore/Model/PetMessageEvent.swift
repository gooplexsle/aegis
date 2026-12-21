import Foundation

public enum PetMessageEvent: Sendable, Equatable {
    case error(SessionInfo, UUID)
    case completion(SessionInfo, Date)
}
