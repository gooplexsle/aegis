import Foundation

/// Converts supported Codex hook payloads into state-store events.
public struct CodexHookDecoder: Sendable {
    public init() {}

    /// Compatibility entrypoint for the shared local endpoint. New callers can
    /// use `PetEventDecoder` to make source routing explicit.
    public func decode(_ request: HookRequest) -> [PetEvent] {
        PetEventDecoder().decode(request)
    }

    func decodePayload(_ payload: [String: Any], request: HookRequest) -> [PetEvent] {
        let eventName = EventPayloadDecoding.firstString(payload, keys: ["hook_event_name", "event_name", "event"]) ?? ""
        if eventName == "PostModelRequest" {
            guard let event = modelRequestFailure(payload: payload, headers: request.headers,
                                                  receivedAt: request.receivedAt) else { return [] }
            return [event]
        }
        guard let sessionID = EventPayloadDecoding.firstString(payload, keys: ["session_id", "sessionId", "sessionID"]) else {
            return []
        }
        guard let kind = eventKind(eventName, payload: payload) else { return [] }
        return [PetEvent(sessionID: "codex:\(sessionID)", seq: EventPayloadDecoding.sequence(request.headers),
                         kind: kind, cwd: EventPayloadDecoding.string(payload["cwd"]),
                         terminal: EventPayloadDecoding.terminalIdentity(request.headers),
                         dedupeKey: CodexHookDecoding.dedupeKey(payload, eventName: eventName),
                         receivedAt: request.receivedAt)]
    }

    private func modelRequestFailure(payload: [String: Any], headers: [String: String],
                                     receivedAt: Date) -> PetEvent? {
        // PostModelRequest runs in both the main thread and spawned subagents.
        // Its session_id can name the shared session, so thread_id is the thread
        // that must be shown in PetX. Codex 0.174.0 supplies these fields.
        guard EventPayloadDecoding.string(payload["kind"]) == "sampling",
              EventPayloadDecoding.firstString(payload, keys: ["agent_id", "agent_type"]) == nil,
              EventPayloadDecoding.string(payload["status"]) == "failed",
              let threadID = EventPayloadDecoding.firstString(payload, keys: ["thread_id"]),
              let turnID = EventPayloadDecoding.firstString(payload, keys: ["turn_id"]),
              let requestID = EventPayloadDecoding.firstString(payload, keys: ["request_id"]),
              let attemptNumber = EventPayloadDecoding.integer(payload["attempt_number"]),
              attemptNumber > 0 else {
            return nil
        }

        let error = EventPayloadDecoding.firstString(payload, keys: ["error"])
        let attempt = "第 \(attemptNumber) 次请求尝试失败"
        let message = error.map { "Codex 模型请求失败（\(attempt)）：\($0)" }
            ?? "Codex 模型请求失败（\(attempt)）"
        let dedupeKey = "codex-model-request:\(threadID.utf8.count):\(threadID):\(turnID.utf8.count):\(turnID):\(requestID.utf8.count):\(requestID):\(attemptNumber)"
        return PetEvent(sessionID: "codex:\(threadID)", seq: EventPayloadDecoding.sequence(headers),
                        kind: .errorObserved(message: message, tool: nil),
                        cwd: EventPayloadDecoding.string(payload["cwd"]),
                        terminal: EventPayloadDecoding.terminalIdentity(headers),
                        dedupeKey: dedupeKey, receivedAt: receivedAt)
    }

    private func eventKind(_ event: String, payload: [String: Any]) -> PetEventKind? {
        let name = EventPayloadDecoding.firstString(payload, keys: ["tool_name"]) ?? "Tool"
        let tool = CodexHookDecoding.makeTool(
            name: name,
            input: EventPayloadDecoding.dictionary(payload["tool_input"]),
            id: EventPayloadDecoding.firstString(payload, keys: ["tool_use_id", "tool_call_id"])
        )
        switch event {
        case "SessionStart": return .sessionStart
        case "UserPromptSubmit": return .promptSubmit
        case "PreToolUse":
            if ["askuserquestion", "request_user_input"].contains(name.lowercased()) {
                return .askUser(tool.summary.isEmpty ? name : tool.summary)
            }
            return .toolStart(tool)
        case "PermissionRequest": return .permissionRequest(tool)
        case "PostToolUse": return .toolEnd(toolUseID: tool.toolUseID)
        case "Stop": return .stop
        case "Interrupt": return .interrupt
        case "SessionEnd": return .sessionEnd
        default: return nil
        }
    }
}

private enum CodexHookDecoding {
    static func makeTool(name: String, input: [String: Any], id: String?) -> ToolInfo {
        let summaryKeys = ["command", "file_path", "pattern", "query", "url", "description", "subject"]
        let summary = summaryKeys.compactMap { key in
            EventPayloadDecoding.string(input[key]).map { "\(key == "file_path" ? "file" : key): \($0)" }
        }.joined(separator: " · ")
        return ToolInfo(name: name, summary: String(summary.prefix(180)), toolUseID: id)
    }

    static func dedupeKey(_ payload: [String: Any], eventName: String) -> String? {
        if let id = EventPayloadDecoding.firstString(payload, keys: ["tool_use_id", "tool_call_id", "event_id"]) {
            return "\(eventName):\(id)"
        }
        guard let turnID = EventPayloadDecoding.firstString(payload, keys: ["turn_id"]) else { return nil }
        if eventName == "PermissionRequest" {
            return "\(eventName):\(turnID):\(EventPayloadDecoding.firstString(payload, keys: ["tool_name"]) ?? "Tool")"
        }
        return ["UserPromptSubmit", "Stop", "Interrupt"].contains(eventName) ? "\(eventName):\(turnID)" : nil
    }
}
