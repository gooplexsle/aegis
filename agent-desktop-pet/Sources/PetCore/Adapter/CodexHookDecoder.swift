import Foundation

/// Converts supported Codex hook payloads into state-store events.
public struct CodexHookDecoder: Sendable {
    public init() {}

    /// Compatibility entrypoint for the local endpoint.
    public func decode(_ request: HookRequest) -> [PetEvent] {
        PetEventDecoder().decode(request)
    }

    func decodePayload(_ payload: [String: Any], request: HookRequest) -> [PetEvent] {
        let eventName = EventPayloadDecoding.firstString(payload, keys: ["hook_event_name", "event_name", "event"]) ?? ""
        if eventName == "PreModelRequest" {
            return modelRequestStart(payload: payload, request: request).map { [$0] } ?? []
        }
        if eventName == "SubagentStop" {
            return subagentFailure(payload: payload, request: request).map { [$0] } ?? []
        }
        if eventName == "PostModelRequest" {
            return modelRequestResult(payload: payload, request: request).map { [$0] } ?? []
        }
        guard let sessionID = sessionID(in: payload) else {
            return []
        }
        guard let kind = eventKind(eventName, payload: payload) else { return [] }
        return [PetEvent(sessionID: "codex:\(sessionID)", seq: EventPayloadDecoding.sequence(request.headers),
                         kind: kind, cwd: EventPayloadDecoding.string(payload["cwd"]),
                         terminal: EventPayloadDecoding.terminalIdentity(request.headers),
                         dedupeKey: CodexHookDecoding.dedupeKey(payload, eventName: eventName),
                         receivedAt: request.receivedAt)]
    }

    private func modelRequestStart(payload: [String: Any], request: HookRequest) -> PetEvent? {
        guard EventPayloadDecoding.string(payload["kind"]) == "sampling",
              EventPayloadDecoding.firstString(payload, keys: ["agent_id", "agent_type"]) == nil,
              let threadID = EventPayloadDecoding.firstString(payload, keys: ["thread_id"]),
              let requestID = EventPayloadDecoding.firstString(payload, keys: ["request_id"]),
              let attempt = EventPayloadDecoding.integer(payload["attempt_number"]), attempt > 0 else { return nil }
        let dedupeKey = CodexHookDecoding.dedupeKey(payload, eventName: "PreModelRequest")
        return PetEvent(sessionID: "codex:\(threadID)", seq: EventPayloadDecoding.sequence(request.headers),
                        kind: .modelRequestStart(requestID: requestID, attempt: attempt),
                        cwd: EventPayloadDecoding.string(payload["cwd"]),
                        terminal: EventPayloadDecoding.terminalIdentity(request.headers), dedupeKey: dedupeKey,
                        receivedAt: request.receivedAt)
    }

    private func modelRequestResult(payload: [String: Any], request: HookRequest) -> PetEvent? {
        guard EventPayloadDecoding.string(payload["kind"]) == "sampling",
              EventPayloadDecoding.firstString(payload, keys: ["agent_id", "agent_type"]) == nil,
              let threadID = EventPayloadDecoding.firstString(payload, keys: ["thread_id"]),
              let requestID = EventPayloadDecoding.firstString(payload, keys: ["request_id"]),
              let attempt = EventPayloadDecoding.integer(payload["attempt_number"]), attempt > 0,
              let status = EventPayloadDecoding.string(payload["status"]),
              ["completed", "failed", "cancelled"].contains(status) else { return nil }
        let error = EventPayloadDecoding.firstString(payload, keys: ["error"])
        let dedupeKey = CodexHookDecoding.dedupeKey(payload, eventName: "PostModelRequest")
        return PetEvent(sessionID: "codex:\(threadID)", seq: EventPayloadDecoding.sequence(request.headers),
                        kind: .modelRequestResult(requestID: requestID, attempt: attempt, status: status,
                                                  error: error),
                        cwd: EventPayloadDecoding.string(payload["cwd"]),
                        terminal: EventPayloadDecoding.terminalIdentity(request.headers), dedupeKey: dedupeKey,
                        receivedAt: request.receivedAt)
    }

    private func subagentFailure(payload: [String: Any], request: HookRequest) -> PetEvent? {
        guard let sessionID = sessionID(in: payload),
              let agentID = EventPayloadDecoding.firstString(payload, keys: ["agent_id"]),
              let agentType = EventPayloadDecoding.firstString(payload, keys: ["agent_type"]) else { return nil }
        let message = EventPayloadDecoding.firstString(payload, keys: ["last_assistant_message"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let status = EventPayloadDecoding.firstString(payload, keys: ["status", "outcome"])?.lowercased()
        let statusReportsFailure = status.map { ["failed", "error", "errored"].contains($0) } ?? false
        let failure = statusReportsFailure || Self.explicitlyReportsFailure(message)
            ? "Codex 子代理 \(agentType) 失败：\(message.map { String($0.prefix(600)) } ?? "未提供错误详情")"
            : nil
        let turnID = EventPayloadDecoding.firstString(payload, keys: ["turn_id"]) ?? ""
        let dedupeKey = "codex-subagent-stop:\(sessionID.utf8.count):\(sessionID):\(turnID.utf8.count):\(turnID):\(agentID.utf8.count):\(agentID)"
        return PetEvent(sessionID: "codex:\(sessionID)", seq: EventPayloadDecoding.sequence(request.headers),
                        kind: .subagentStop(agentID: agentID, agentType: agentType, failure: failure),
                        cwd: EventPayloadDecoding.string(payload["cwd"]),
                        terminal: EventPayloadDecoding.terminalIdentity(request.headers), dedupeKey: dedupeKey,
                        receivedAt: request.receivedAt)
    }

    private func sessionID(in payload: [String: Any]) -> String? {
        EventPayloadDecoding.firstString(payload, keys: ["session_id", "sessionId", "sessionID"])
    }

    private static func explicitlyReportsFailure(_ message: String?) -> Bool {
        guard let message else { return false }
        let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let failureMarkers = [
            "error:", "failed:", "failure:", "exception:", "❌",
            "subagent failed", "agent failed", "task failed", "failed to ",
            "could not complete", "couldn't complete", "unable to complete", "unable to finish"
        ]
        return failureMarkers.contains(where: normalized.contains)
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
        case "SubagentStart":
            guard let agentID = EventPayloadDecoding.string(payload["agent_id"]),
                  let agentType = EventPayloadDecoding.string(payload["agent_type"]) else { return nil }
            return .subagentStart(agentID: agentID, agentType: agentType)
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
        case "PreCompact": return .compactStart(trigger: EventPayloadDecoding.string(payload["trigger"]) ?? "auto")
        case "PostCompact": return .compactEnd(trigger: EventPayloadDecoding.string(payload["trigger"]) ?? "auto")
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
        if eventName == "PostModelRequest",
           let requestID = EventPayloadDecoding.firstString(payload, keys: ["request_id"]),
           let attempt = EventPayloadDecoding.integer(payload["attempt_number"]) {
            return "\(eventName):\(requestID):\(attempt)"
        }
        if eventName == "PreModelRequest",
           let requestID = EventPayloadDecoding.firstString(payload, keys: ["request_id"]),
           let attempt = EventPayloadDecoding.integer(payload["attempt_number"]) {
            return "\(eventName):\(requestID):\(attempt)"
        }
        if ["PreCompact", "PostCompact"].contains(eventName),
           let turnID = EventPayloadDecoding.firstString(payload, keys: ["turn_id"]) {
            return "\(eventName):\(turnID):\(EventPayloadDecoding.string(payload["trigger"]) ?? "auto")"
        }
        if ["SubagentStart", "SubagentStop"].contains(eventName),
           let agentID = EventPayloadDecoding.firstString(payload, keys: ["agent_id"]),
           let turnID = EventPayloadDecoding.firstString(payload, keys: ["turn_id"]) {
            return "\(eventName):\(turnID):\(agentID)"
        }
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
