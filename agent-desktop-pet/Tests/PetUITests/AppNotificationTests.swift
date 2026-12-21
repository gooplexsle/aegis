import XCTest
import PetCore
@testable import PetUI

@MainActor
final class AppNotificationTests: XCTestCase {
    func testAcknowledgingOrReplacingErrorsRemovesOnlyTheirMainAgentNotifications() throws {
        let first = pendingError("codex:first", source: .mainAgent)
        let continuing = pendingError("codex:continuing", source: .mainAgent)
        let subagent = pendingError("codex:child", source: .subagent)
        let previous = snapshot(sessions: [first, continuing, subagent])

        var replacement = pendingError("codex:first", source: .mainAgent)
        replacement.pendingErrorID = UUID()
        let continuingAcknowledged = acknowledged(continuing)
        let current = snapshot(sessions: [replacement, continuingAcknowledged, subagent])

        XCTAssertEqual(AppController.errorNotificationRemovals(from: previous, to: current), [
            try XCTUnwrap(first.pendingErrorID),
            try XCTUnwrap(continuing.pendingErrorID)
        ])
    }

    func testNoRemovalForUnchangedErrorOrSubagentOnlyChange() {
        let main = pendingError("codex:main", source: .mainAgent)
        let child = pendingError("codex:child", source: .subagent)
        XCTAssertTrue(AppController.errorNotificationRemovals(
            from: snapshot(sessions: [main, child]),
            to: snapshot(sessions: [main])
        ).isEmpty)
    }

    private func pendingError(_ id: String, source: PetErrorSource) -> SessionInfo {
        var session = SessionInfo(id: id, cwd: "/Projects/\(id)", now: Date(timeIntervalSince1970: 1_000))
        session.state = .error
        session.hasPendingError = true
        session.pendingErrorID = UUID()
        session.pendingErrorSource = source
        return session
    }

    private func acknowledged(_ session: SessionInfo) -> SessionInfo {
        var result = session
        result.hasPendingError = false
        result.pendingErrorID = nil
        return result
    }

    private func snapshot(sessions: [SessionInfo]) -> PetSnapshot {
        PetSnapshot(state: .idle, stateSince: Date(timeIntervalSince1970: 0), primary: nil,
                    sessions: sessions, toolPulse: 0, notice: nil)
    }
}
