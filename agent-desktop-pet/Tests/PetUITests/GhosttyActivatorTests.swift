import XCTest
@testable import PetUI

@MainActor
final class GhosttyActivatorTests: XCTestCase {
    func testFocusScriptTargetsTheRequestedGhosttySurface() {
        let script = GhosttyActivator.focusScript(surfaceID: "surface-123")

        XCTAssertTrue(script.contains("tell application \"Ghostty\""))
        XCTAssertTrue(script.contains("terminal id \"surface-123\""))
        XCTAssertTrue(script.contains("focus targetTerminal"))
    }

    func testFocusScriptEscapesSurfaceIDAsAnAppleScriptString() {
        let script = GhosttyActivator.focusScript(surfaceID: "surface-\\\"123")

        XCTAssertTrue(script.contains("terminal id \"surface-\\\\\\\"123\""))
    }

    func testMissingSurfaceIDDoesNotAttemptToControlGhostty() {
        XCTAssertFalse(GhosttyActivator().focus(surfaceID: nil))
        XCTAssertFalse(GhosttyActivator().focus(surfaceID: ""))
    }
}
