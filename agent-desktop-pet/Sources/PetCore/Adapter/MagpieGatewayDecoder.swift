import Foundation

/// Converts Magpie gateway envelopes into error and retry events.
public struct MagpieGatewayDecoder: Sendable {
    public init() {}

    public func decode(_ request: HookRequest) -> [PetEvent] {
        guard request.headers["x-pet-agent"] == "magpie",
              let payload = EventPayloadDecoding.payload(in: request) else { return [] }
        return decodePayload(payload, request: request)
    }

    func decodePayload(_ payload: [String: Any], request: HookRequest) -> [PetEvent] {
        guard let event = requestEvent(payload: payload, headers: request.headers,
                                      receivedAt: request.receivedAt) else { return [] }
        return [event]
    }

    private func requestEvent(payload: [String: Any], headers: [String: String],
                              receivedAt: Date) -> PetEvent? {
        // Magpie emits schema + event type. Accept `event_type` as a fallback
        // for envelope producers that use `type` for the schema identifier.
        let schema = EventPayloadDecoding.firstString(payload, keys: ["schema", "event_schema"])
        let type = EventPayloadDecoding.firstString(payload, keys: ["type"])
        let hasMagpieSchema = schema == "magpie.gateway-event.v1" || type == "magpie.gateway-event.v1"
        guard hasMagpieSchema else { return nil }

        let eventType = type == "magpie.gateway-event.v1"
            ? EventPayloadDecoding.firstString(payload, keys: ["event_type", "event"])
            : type
        guard ["request.error", "request.retry", "provider.retry"].contains(eventType ?? "") else { return nil }

        let conversation = EventPayloadDecoding.firstString(payload, keys: ["conversation", "conversation_id"])
        let eventID = EventPayloadDecoding.firstString(payload, keys: ["id", "event_id"])
        let sessionIdentity = conversation ?? eventID
        guard let sessionIdentity else { return nil }

        let project = EventPayloadDecoding.firstString(payload, keys: ["project"])
        let cwd = EventPayloadDecoding.firstString(payload, keys: ["cwd"]) ?? project
        let dedupeKey: String
        if let eventID {
            dedupeKey = "magpie:\(eventID.utf8.count):\(eventID)"
        } else {
            let time = EventPayloadDecoding.firstString(payload, keys: ["time", "timestamp"]) ?? ""
            dedupeKey = "magpie:\(sessionIdentity.utf8.count):\(sessionIdentity):\(eventType ?? "event"):\(time.utf8.count):\(time)"
        }

        // Retry is active work rather than a final error. It clears any
        // per-attempt error reminder that was superseded by this retry.
        guard eventType == "request.error" else {
            let message = retryMessage(type: eventType ?? "", payload: payload)
            return PetEvent(sessionID: "magpie:\(sessionIdentity)",
                            seq: EventPayloadDecoding.sequence(headers),
                            kind: .retryObserved(message: message), cwd: cwd,
                            terminal: EventPayloadDecoding.terminalIdentity(headers),
                            dedupeKey: dedupeKey, receivedAt: receivedAt)
        }

        let errorValue = payload["error"]
        let errorObject = EventPayloadDecoding.dictionary(errorValue)
        let errorMessage = EventPayloadDecoding.firstString(errorObject, keys: ["message", "details"])
            ?? EventPayloadDecoding.string(errorValue)
        let message = errorMessage.map { "Magpie 接口请求失败：\($0)" }
            ?? "Magpie 接口请求失败"

        return PetEvent(sessionID: "magpie:\(sessionIdentity)",
                        seq: EventPayloadDecoding.sequence(headers),
                        kind: .errorObserved(message: message, tool: nil), cwd: cwd,
                        terminal: EventPayloadDecoding.terminalIdentity(headers),
                        dedupeKey: dedupeKey, receivedAt: receivedAt)
    }

    private func retryMessage(type: String, payload: [String: Any]) -> String {
        let attempt = EventPayloadDecoding.integer(payload["retryCount"])
            ?? EventPayloadDecoding.integer(payload["retry_count"])
            ?? EventPayloadDecoding.integer(payload["attempt"])
        let attemptText = attempt.map { "（第 \($0) 次尝试）" } ?? ""
        if type == "provider.retry" {
            let provider = EventPayloadDecoding.dictionary(payload["provider"])
            let providerName = EventPayloadDecoding.firstString(provider, keys: ["name", "id"])
            let model = EventPayloadDecoding.firstString(provider, keys: ["model"])
                ?? EventPayloadDecoding.firstString(payload, keys: ["model"])
            let target = [providerName, model].compactMap { $0 }.joined(separator: " / ")
            return target.isEmpty
                ? "Magpie 正在切换提供方重试\(attemptText)"
                : "Magpie 正在切换提供方重试\(attemptText)：\(target)"
        }
        return "Magpie 正在重试接口请求\(attemptText)"
    }
}
