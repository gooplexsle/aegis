import Foundation

/// Routes the shared receiver endpoint to an explicitly identified event source.
/// Headerless payloads retain the original Codex hook compatibility behavior.
public struct PetEventDecoder: Sendable {
    public init() {}

    public func decode(_ request: HookRequest) -> [PetEvent] {
        guard let payload = EventPayloadDecoding.payload(in: request) else { return [] }
        switch request.headers["x-pet-agent"] {
        case .none, .some("codex"):
            return CodexHookDecoder().decodePayload(payload, request: request)
        case .some("magpie"):
            return MagpieGatewayDecoder().decodePayload(payload, request: request)
        default:
            // Explicit identities from older integrations must never be
            // reinterpreted as a supported source based on payload contents.
            return []
        }
    }
}
