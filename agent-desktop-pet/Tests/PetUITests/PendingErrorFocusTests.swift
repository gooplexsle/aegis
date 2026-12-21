import XCTest
import PetCore
@testable import PetUI

@MainActor
final class PendingErrorFocusTests: XCTestCase {
    func testWaitingAggregateClickSelectsOtherSessionPendingError() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        var failed = SessionInfo(id: "failed-thread", cwd: "/projects/failed", now: now)
        failed.state = .error
        failed.hasPendingError = true
        failed.pendingErrorID = UUID()
        failed.pendingErrorMessage = "stream disconnected before completion"

        var waiting = SessionInfo(id: "approval-thread", cwd: "/projects/approval", now: now)
        waiting.state = .waitingApproval
        waiting.waitingText = "Allow Bash ls"

        let snapshot = PetSnapshot(state: .waitingApproval, stateSince: now, primary: waiting,
                                   sessions: [failed, waiting], toolPulse: 0, notice: nil)
        let focused = try XCTUnwrap(AppController.focusedPendingError(in: snapshot))

        XCTAssertEqual(focused.id, failed.id)
        XCTAssertEqual(focused.pendingErrorID, failed.pendingErrorID)
        XCTAssertEqual(focused.pendingErrorMessage, "stream disconnected before completion")
    }

    func testWaitingPrimaryKeepsItsOwnPendingErrorAsFocus() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        var waiting = SessionInfo(id: "same-thread", cwd: "/projects/current", now: now)
        waiting.state = .waitingInput
        waiting.waitingText = "What should I do?"
        waiting.hasPendingError = true
        waiting.pendingErrorID = UUID()
        waiting.pendingErrorMessage = "provider connection failed"

        let snapshot = PetSnapshot(state: .waitingInput, stateSince: now, primary: waiting,
                                   sessions: [waiting], toolPulse: 0, notice: nil)
        let focused = try XCTUnwrap(AppController.focusedPendingError(in: snapshot))

        XCTAssertEqual(focused.id, waiting.id)
        XCTAssertEqual(focused.pendingErrorID, waiting.pendingErrorID)
        XCTAssertEqual(focused.pendingErrorMessage, "provider connection failed")
    }

    func testFocusUsesTheFirstDisplayedMainAgentErrorAndSkipsSubagentErrors() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        var earlier = SessionInfo(id: "earlier", cwd: "/projects/earlier", now: now)
        earlier.hasPendingError = true
        earlier.pendingErrorID = UUID()
        earlier.pendingErrorMessage = "earlier failure"

        var subagent = SessionInfo(id: "subagent", cwd: "/projects/subagent", now: now)
        subagent.hasPendingError = true
        subagent.pendingErrorSource = .subagent
        subagent.pendingErrorID = UUID()
        subagent.pendingErrorMessage = "child failure"

        var latest = SessionInfo(id: "latest", cwd: "/projects/latest", now: now)
        latest.hasPendingError = true
        latest.pendingErrorID = UUID()
        latest.pendingErrorMessage = "latest failure"

        let snapshot = PetSnapshot(state: .thinking, stateSince: now, primary: subagent,
                                   sessions: [earlier, subagent, latest], toolPulse: 0, notice: nil)
        let focused = try XCTUnwrap(AppController.focusedPendingError(in: snapshot))

        XCTAssertEqual(focused.id, latest.id,
                       "The acknowledgement target follows the last displayed main-agent error")
        XCTAssertEqual(focused.pendingErrorID, latest.pendingErrorID)

        let primarySnapshot = PetSnapshot(state: .error, stateSince: now, primary: earlier,
                                           sessions: [earlier, latest], toolPulse: 0, notice: nil)
        XCTAssertEqual(AppController.focusedPendingError(in: primarySnapshot)?.id, earlier.id,
                       "An eligible primary error remains the first displayed reminder")
    }

    func testExplicitDetailCloseCapturesSessionAndDisplayedErrorID() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let errorID = UUID()
        var displayed = SessionInfo(id: "codex:thread-42", cwd: "/projects/app", now: now)
        displayed.hasPendingError = true
        displayed.pendingErrorID = errorID

        let acknowledgement = try XCTUnwrap(SessionPopoverController.acknowledgement(for: displayed))

        XCTAssertEqual(acknowledgement, PendingErrorAcknowledgement(sessionID: displayed.id, errorID: errorID))
        XCTAssertNil(SessionPopoverController.acknowledgement(for: SessionInfo(
            id: "codex:thread-43", cwd: "/projects/app", now: now)))
    }
}
