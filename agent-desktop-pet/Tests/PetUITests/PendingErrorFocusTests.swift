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

    func testBubbleClickTargetsTheDisplayedPendingErrorIdentity() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        var failed = SessionInfo(id: "codex:request-1", cwd: "/projects/api", now: now)
        failed.state = .error
        failed.hasPendingError = true
        failed.pendingErrorID = UUID()
        failed.pendingErrorMessage = "provider returned an error"

        let snapshot = PetSnapshot(state: .error, stateSince: now, primary: failed,
                                   sessions: [failed], toolPulse: 0, notice: nil)
        let clickedError = try XCTUnwrap(AppController.errorToAcknowledge(for: .bubble, in: snapshot))

        XCTAssertEqual(clickedError.id, failed.id)
        XCTAssertEqual(clickedError.pendingErrorID, failed.pendingErrorID)
        XCTAssertEqual(AppController.bubbleAcknowledgement(in: snapshot, displayedCompletionID: nil), .error(failed))
    }

    func testCompletionBubbleClickDoesNotAcknowledgeABackgroundError() {
        let now = Date(timeIntervalSince1970: 1_000)
        let completionID = CompletionPresentation.Notice.ID(sessionID: "codex:completed", completedAt: now)
        var failed = SessionInfo(id: "codex:failed", cwd: "/projects/failed", now: now)
        failed.state = .error
        failed.hasPendingError = true
        failed.pendingErrorID = UUID()
        let snapshot = PetSnapshot(state: .error, stateSince: now, primary: failed,
                                   sessions: [failed], toolPulse: 0, notice: nil)

        let action = AppController.bubbleAcknowledgement(in: snapshot, displayedCompletionID: completionID)

        XCTAssertEqual(action, .completion(completionID))
        XCTAssertEqual(snapshot.sessions.first?.pendingErrorID, failed.pendingErrorID)
        XCTAssertTrue(snapshot.sessions[0].hasPendingError)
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
