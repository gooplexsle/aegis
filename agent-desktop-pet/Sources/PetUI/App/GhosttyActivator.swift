import AppKit
import os

@MainActor
final class GhosttyActivator {
    private let logger = Logger(subsystem: "local.claudepet", category: "ghostty")

    func focus(surfaceID: String?) -> Bool {
        guard let surfaceID, !surfaceID.isEmpty else { return false }
        guard let script = NSAppleScript(source: Self.focusScript(surfaceID: surfaceID)) else { return false }

        var error: NSDictionary?
        _ = script.executeAndReturnError(&error)
        guard error == nil else {
            logger.error("Could not focus Ghostty surface because AppleScript failed")
            return false
        }

        return true
    }

    static func focusScript(surfaceID: String) -> String {
        let escapedSurfaceID = surfaceID
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        tell application "Ghostty"
            set targetTerminal to terminal id "\(escapedSurfaceID)"
            focus targetTerminal
        end tell
        """
    }
}
