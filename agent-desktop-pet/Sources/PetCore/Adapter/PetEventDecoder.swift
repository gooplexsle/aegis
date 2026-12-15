import Foundation

/// Decodes the local receiver's Codex hook payloads.
/// Headerless payloads retain compatibility with older Codex hook scripts.
public struct PetEventDecoder: Sendable {
    public init() {}

    public func decode(_ request: HookRequest) -> [PetEvent] {
        guard request.headers["x-pet-agent"].map({ $0 == "codex" }) ?? true,
              let payload = EventPayloadDecoding.payload(in: request) else { return [] }
        return CodexHookDecoder().decodePayload(payload, request: request)
    }
}
