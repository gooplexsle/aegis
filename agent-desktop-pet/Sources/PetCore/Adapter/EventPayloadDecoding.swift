import Foundation

/// JSON and transport metadata shared by the supported event sources.
/// Header names have already been lowercased by `EventReceiver`.
enum EventPayloadDecoding {
    static func payload(in request: HookRequest) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
    }

    static func sequence(_ headers: [String: String]) -> UInt64 {
        guard let seconds = Double(headers["x-pet-ts"] ?? ""), seconds > 0 else { return 0 }
        let nanos = seconds * 1_000_000_000
        return nanos < Double(UInt64.max) ? UInt64(nanos) : 0
    }

    static func terminalIdentity(_ headers: [String: String]) -> TerminalIdentity? {
        let terminal = TerminalIdentity(
            termProgram: headers["x-pet-term"], termSessionID: headers["x-pet-tsid"],
            itermSessionID: headers["x-pet-itsid"], tmuxPane: headers["x-pet-tmux"], tty: nil,
            ghosttySurfaceID: headers["x-pet-ghostty"], pid: headers["x-pet-ppid"].flatMap(Int32.init)
        )
        return [terminal.termProgram, terminal.termSessionID, terminal.itermSessionID,
                terminal.tmuxPane, terminal.ghosttySurfaceID, terminal.pid.map(String.init)]
            .contains(where: { $0 != nil }) ? terminal : nil
    }

    static func firstString(_ value: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let text = string(value[key]), !text.isEmpty { return text }
        }
        return nil
    }

    static func string(_ value: Any?) -> String? { value as? String }
    static func integer(_ value: Any?) -> Int? { value as? Int }
    static func dictionary(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
}
