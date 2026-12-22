import PetCore
import UserNotifications
import XCTest
@testable import PetUI

@MainActor
final class MacOSNotificationCenterTests: XCTestCase {
    func testForegroundNotificationsAppearAsBannerAndInNotificationCenter() {
        XCTAssertEqual(MacOSNotificationCenter.foregroundPresentationOptions(), [.banner, .list])
    }

    func testErrorRequestCarriesGhosttyTargetAndReadableSummary() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let errorID = UUID()
        var session = SessionInfo(id: "codex:thread-1", cwd: "/Projects/Example", now: now)
        session.pendingErrorMessage = " provider   timed out "
        session.terminal = TerminalIdentity(ghosttySurfaceID: "surface-1")

        let request = MacOSNotificationCenter.errorRequest(for: session, errorID: errorID)
        let userInfo = request.content.userInfo

        XCTAssertEqual(request.identifier, MacOSNotificationCenter.errorIdentifier(errorID))
        XCTAssertEqual(request.content.title, "Codex 错误 · Example")
        XCTAssertEqual(request.content.body, "provider timed out")
        XCTAssertEqual(MacOSNotificationCenter.action(from: userInfo),
                       .error(sessionID: session.id, errorID: errorID, ghosttySurfaceID: "surface-1"))
    }

    func testErrorRequestUsesFallbackForEmptySummaryAndBoundsLongSummary() {
        let now = Date(timeIntervalSince1970: 1_000)
        var session = SessionInfo(id: "codex:thread-empty", cwd: "/Projects/Empty", now: now)
        session.pendingErrorMessage = " \n  "
        XCTAssertEqual(MacOSNotificationCenter.errorRequest(for: session, errorID: UUID()).content.body,
                       "打开 Aegis 查看错误详情")

        session.pendingErrorMessage = String(repeating: "x", count: 240)
        let request = MacOSNotificationCenter.errorRequest(for: session, errorID: UUID())
        XCTAssertEqual(request.content.body.count, 180)
    }

    func testCompletionRequestCarriesItsExactQueueIdentity() throws {
        let completedAt = Date(timeIntervalSince1970: 1_234.5)
        var session = SessionInfo(id: "codex:thread-2", cwd: "/Projects/Finished", now: completedAt)
        session.lastCompletedTurnAt = completedAt
        session.terminal = TerminalIdentity(ghosttySurfaceID: "surface-2")

        let request = MacOSNotificationCenter.completionRequest(for: session, completedAt: completedAt)

        XCTAssertEqual(request.identifier,
                       MacOSNotificationCenter.completionIdentifier(sessionID: session.id,
                                                                    completedAt: completedAt))
        XCTAssertEqual(request.content.title, "Codex 任务已完成")
        XCTAssertEqual(request.content.body, "项目 Finished 已完成")
        XCTAssertEqual(MacOSNotificationCenter.action(from: request.content.userInfo),
                       .completion(sessionID: session.id, completedAt: completedAt,
                                  ghosttySurfaceID: "surface-2"))
    }

    func testCompletionRequestUsesSingleLineSessionTitleAndKeepsProjectInBody() {
        let completedAt = Date(timeIntervalSince1970: 1_234.5)
        var session = SessionInfo(id: "codex:thread-title", cwd: "/Projects/Finished", now: completedAt)
        session.title = "  Ship   the release\nwith notes  "

        let request = MacOSNotificationCenter.completionRequest(for: session, completedAt: completedAt)

        XCTAssertEqual(request.content.title, "Ship the release with notes")
        XCTAssertEqual(request.content.body, "项目 Finished 已完成")
    }

    func testCompletionRequestFallsBackForBlankTitleAndBoundsLongTitle() {
        let completedAt = Date(timeIntervalSince1970: 1_234.5)
        var session = SessionInfo(id: "codex:thread-blank", cwd: "/Projects/Finished", now: completedAt)
        session.title = " \n \t "
        XCTAssertEqual(MacOSNotificationCenter.completionRequest(for: session, completedAt: completedAt)
            .content.title, "Codex 任务已完成")

        session.title = String(repeating: "x", count: 150)
        let title = MacOSNotificationCenter.completionRequest(for: session, completedAt: completedAt).content.title
        XCTAssertEqual(title.count, 100)
        XCTAssertTrue(title.hasPrefix("x"))
        XCTAssertTrue(title.hasSuffix("…"))
    }

    func testTestRequestsAreClearlyLabeledAndKeepTheMessageHistoryAction() throws {
        let date = Date(timeIntervalSince1970: 2_000)
        let errorID = UUID()
        let errorSession = SessionInfo(id: "aegis:test:error", cwd: "/Aegis-Test/error-1", now: date)
        let completionSession = SessionInfo(id: "aegis:test:completion", cwd: "/Aegis-Test/completion-1", now: date)

        let errorRequest = MacOSNotificationCenter.testErrorRequest(for: errorSession, errorID: errorID)
        let completionRequest = MacOSNotificationCenter.testCompletionRequest(for: completionSession,
                                                                               completedAt: date)

        XCTAssertTrue(errorRequest.identifier.hasPrefix("aegis.test."))
        XCTAssertEqual(errorRequest.content.title, "Aegis 测试错误 · error-1")
        XCTAssertEqual(MacOSNotificationCenter.action(from: errorRequest.content.userInfo),
                       .error(sessionID: errorSession.id, errorID: errorID, ghosttySurfaceID: nil))
        XCTAssertTrue(completionRequest.identifier.hasPrefix("aegis.test."))
        XCTAssertEqual(completionRequest.content.title, "Aegis 测试完成")
        XCTAssertEqual(MacOSNotificationCenter.action(from: completionRequest.content.userInfo),
                       .completion(sessionID: completionSession.id, completedAt: date,
                                  ghosttySurfaceID: nil))
        XCTAssertNotEqual(errorRequest.identifier, completionRequest.identifier)
    }

    func testCompletionIdentifiersSeparateSameSessionTurnsAndSessions() {
        let completedAt = Date(timeIntervalSince1970: 1_234.5)
        let nextCompletedAt = completedAt.addingTimeInterval(0.000001)
        let firstTurnIdentifier = MacOSNotificationCenter.completionIdentifier(
            sessionID: "codex:thread-3",
            completedAt: completedAt
        )
        let nextTurnIdentifier = MacOSNotificationCenter.completionIdentifier(
            sessionID: "codex:thread-3",
            completedAt: nextCompletedAt
        )
        let otherSessionIdentifier = MacOSNotificationCenter.completionIdentifier(
            sessionID: "codex:thread-4",
            completedAt: completedAt
        )

        XCTAssertNotEqual(firstTurnIdentifier, nextTurnIdentifier)
        XCTAssertNotEqual(firstTurnIdentifier, otherSessionIdentifier)
    }

    func testMixedNotificationActionsRestoreEachTarget() {
        let completedAt = Date(timeIntervalSince1970: 1_500.25)
        let nextCompletedAt = completedAt.addingTimeInterval(0.000001)
        let errorID = UUID()
        let errorSession = SessionInfo(id: "codex:thread-error", cwd: "/Projects/Error", now: completedAt)
        let firstCompletedSession = SessionInfo(id: "codex:thread-finished", cwd: "/Projects/Finished", now: completedAt)
        let secondCompletedSession = SessionInfo(id: "codex:thread-finished", cwd: "/Projects/Finished", now: nextCompletedAt)

        let requests = [
            MacOSNotificationCenter.errorRequest(for: errorSession, errorID: errorID),
            MacOSNotificationCenter.completionRequest(for: firstCompletedSession, completedAt: completedAt),
            MacOSNotificationCenter.completionRequest(for: secondCompletedSession, completedAt: nextCompletedAt)
        ]
        let actions = requests.map { MacOSNotificationCenter.action(from: $0.content.userInfo) }

        XCTAssertEqual(actions.count, 3)
        XCTAssertEqual(actions[0], .error(sessionID: errorSession.id, errorID: errorID, ghosttySurfaceID: nil))
        XCTAssertEqual(actions[1], .completion(sessionID: firstCompletedSession.id, completedAt: completedAt,
                                                ghosttySurfaceID: nil))
        XCTAssertEqual(actions[2], .completion(sessionID: secondCompletedSession.id, completedAt: nextCompletedAt,
                                                ghosttySurfaceID: nil))
    }

    func testMalformedNotificationPayloadsHaveNoSelectionAction() {
        XCTAssertNil(MacOSNotificationCenter.action(from: [:]))
        XCTAssertNil(MacOSNotificationCenter.action(from: [
            "kind": "error",
            "sessionID": "codex:thread-invalid",
            "errorID": "not-a-uuid"
        ]))
        XCTAssertNil(MacOSNotificationCenter.action(from: [
            "kind": "completion",
            "sessionID": "codex:thread-invalid",
            "completedAt": "not-a-number"
        ]))
    }
}
