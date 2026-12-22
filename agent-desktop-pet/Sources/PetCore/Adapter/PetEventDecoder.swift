import Foundation

/// Decodes the local receiver's Codex hook payloads.
/// Headerless payloads retain compatibility with older Codex hook scripts.
public struct PetEventDecoder: Sendable {
    private let hookDecoder: CodexHookDecoder

    public init(sessionIndexURL: URL? = nil) {
        hookDecoder = CodexHookDecoder(sessionIndexURL: sessionIndexURL)
    }

    public func decode(_ request: HookRequest) -> [PetEvent] {
        hookDecoder.decode(request)
    }
}
