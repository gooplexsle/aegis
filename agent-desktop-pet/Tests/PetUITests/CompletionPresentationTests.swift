import XCTest
import PetCore
@testable import PetUI

@MainActor
final class CompletionPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)

    private func session(_ id: String, state: PetState, at date: Date? = nil,
                         project: String = "project") -> SessionInfo {
        let date = date ?? now
        var result = SessionInfo(id: id, cwd: "/projects/\(project)", now: date)
        result.state = state
        return result
    }

    private func snapshot(_ sessions: [SessionInfo], primary: SessionInfo? = nil) -> PetSnapshot {
        let primary = primary ?? sessions.first
        return PetSnapshot(state: primary?.state ?? .idle, stateSince: now, primary: primary,
                           sessions: sessions, toolPulse: 4, notice: nil)
    }

    func testCompletionShowsItsProjectAndSessionWhileAnotherSessionWorks() throws {
        let completed = session("codex:12345678-aaaa", state: .done, project: "finished-app")
        let working = session("codex:87654321-bbbb", state: .toolRunning, project: "working-app")
        let original = snapshot([completed, working], primary: working)
        var presentation = CompletionPresentation()
        presentation.observe(original, now: now)

        let displayed = presentation.renderingSnapshot(from: original)
        XCTAssertEqual(displayed.state, .done)
        XCTAssertEqual(displayed.primary?.id, completed.id)
        XCTAssertEqual(displayed.sessions, original.sessions, "Session list must retain the real activity")
        XCTAssertEqual(displayed.toolPulse, original.toolPulse)
        XCTAssertEqual(original.state, .toolRunning)
        let content = try XCTUnwrap(BubbleLayer.makeContent(for: .done, snapshot: displayed))
        XCTAssertEqual(content.title, "Codex · 12345678 已完成")
        XCTAssertEqual(content.subtitle, "项目 finished-app")
    }

    func testStopCompletionSurvivesStickyErrorAndDoneHoldExpiry() throws {
        let completedAt = now.addingTimeInterval(1)
        var failed = session("codex:failed", state: .error, at: now)
        failed.hasPendingError = true
        failed.pendingErrorID = UUID()
        failed.pendingErrorMessage = "provider timeout"
        failed.lastCompletedTurnAt = completedAt
        let duringError = snapshot([failed])

        var presentation = CompletionPresentation()
        presentation.observe(duringError, now: completedAt)
        XCTAssertNil(presentation.current, "An error keeps display priority")
        XCTAssertEqual(presentation.pending.map(\.id.sessionID), [failed.id],
                       "Stop is queued even though the sticky error masks the session state")

        var acknowledged = session(failed.id, state: .idle, at: completedAt.addingTimeInterval(4))
        acknowledged.lastCompletedTurnAt = completedAt
        let afterErrorReview = snapshot([acknowledged])
        presentation.observe(afterErrorReview, now: completedAt.addingTimeInterval(4))
        XCTAssertEqual(presentation.current?.id.sessionID, failed.id)
        XCTAssertEqual(presentation.current?.id.completedAt, completedAt)
        let displayed = presentation.renderingSnapshot(from: afterErrorReview)
        XCTAssertEqual(displayed.state, .done)
        XCTAssertEqual(displayed.primary?.lastCompletedTurnAt, completedAt)
    }

    func testThinkingBubbleShowsSubagentCountAndRetryAttempt() throws {
        var working = session("codex:thread", state: .thinking)
        working.activeSubagents = ["agent-a": "worker", "agent-b": "reviewer"]
        let originalSnapshot = snapshot([working])
        let content = try XCTUnwrap(BubbleLayer.makeContent(for: .thinking, snapshot: originalSnapshot))
        XCTAssertEqual(content.title, "正在运行 2 个子代理")
        XCTAssertEqual(content.subtitle, "项目 project · 2 个子代理")

        working.activeSubagents = [:]
        working.activeModelRequestAttempt = 3
        let retry = try XCTUnwrap(BubbleLayer.makeContent(for: .thinking, snapshot: snapshot([working])))
        XCTAssertEqual(retry.title, "正在重试模型请求（第 3 次）")
    }

    func testThinkingBubbleShowsCompactionTrigger() throws {
        var working = session("codex:thread", state: .thinking)
        working.compactingTrigger = "auto"
        let content = try XCTUnwrap(BubbleLayer.makeContent(for: .thinking, snapshot: snapshot([working])))
        XCTAssertEqual(content.title, "正在压缩上下文（auto）")
    }

    func testCompletionHasNoFiveOrThirtySecondExpiry() throws {
        let completed = session("codex:session-1", state: .done)
        let original = snapshot([completed])
        var presentation = CompletionPresentation()
        presentation.observe(original, now: now)
        let id = try XCTUnwrap(presentation.current?.id)
        let idle = snapshot([session(completed.id, state: .idle)])

        for seconds in [TimeInterval(5), 30, 3_600] {
            presentation.observe(idle, now: now.addingTimeInterval(seconds))
            XCTAssertEqual(presentation.current?.id, id)
            XCTAssertEqual(presentation.renderingSnapshot(from: idle).state, .done)
        }
        // Rendering the retained notice does not depend on another hook/snapshot.
        XCTAssertEqual(presentation.renderingSnapshot(from: idle).primary?.id, completed.id)
        XCTAssertTrue(presentation.pending.isEmpty)
    }

    func testAcknowledgedCompletionDoesNotReplayButANewTurnCanNotify() throws {
        let completed = session("codex:session-1", state: .done)
        let original = snapshot([completed])
        var presentation = CompletionPresentation()
        presentation.observe(original, now: now)
        let id = try XCTUnwrap(presentation.current?.id)
        presentation.observe(original, now: now.addingTimeInterval(30))
        XCTAssertEqual(presentation.current?.id, id)
        XCTAssertTrue(presentation.pending.isEmpty)
        XCTAssertTrue(presentation.acknowledge(id, in: original))
        presentation.observe(original, now: now.addingTimeInterval(31))
        XCTAssertNil(presentation.current, "A confirmed completion must not replay")

        let completedAgain = session(completed.id, state: .done, at: now.addingTimeInterval(32))
        presentation.observe(snapshot([completedAgain]), now: now.addingTimeInterval(32))
        XCTAssertEqual(presentation.current?.session.stateSince, completedAgain.stateSince)
        XCTAssertNotEqual(presentation.current?.id, id)
    }

    func testClicksConfirmOnlyTheCurrentCompletionAndShowTheNextWithoutANewSnapshot() throws {
        let first = session("codex:first", state: .done)
        let second = session("codex:second", state: .done, at: now.addingTimeInterval(1))
        let original = snapshot([first, second])
        var presentation = CompletionPresentation()
        presentation.observe(original, now: now)
        let firstID = try XCTUnwrap(presentation.current?.id)
        let secondID = try XCTUnwrap(presentation.pending.first?.id)
        XCTAssertEqual(presentation.current?.session.id, first.id)
        XCTAssertEqual(presentation.pending.map(\.session.id), [second.id])

        XCTAssertFalse(presentation.acknowledge(secondID, in: original), "A queued notice cannot be acknowledged early")
        XCTAssertTrue(presentation.acknowledge(firstID, in: original))
        XCTAssertEqual(presentation.current?.session.id, second.id)
        XCTAssertEqual(presentation.renderingSnapshot(from: original).primary?.id, second.id)
        XCTAssertFalse(presentation.acknowledge(firstID, in: original), "A stale click cannot consume the next notice")
        XCTAssertTrue(presentation.acknowledge(secondID, in: original))
        XCTAssertNil(presentation.current)
        XCTAssertTrue(presentation.pending.isEmpty)
    }

    func testWindowRevealIsRequestedOncePerCompletionNotice() throws {
        let first = session("codex:first", state: .done)
        let second = session("codex:second", state: .done, at: now.addingTimeInterval(1))
        var presentation = CompletionPresentation()
        let firstSnapshot = snapshot([first])
        let both = snapshot([first, second])
        presentation.observe(firstSnapshot, now: now)
        let firstID = try XCTUnwrap(presentation.current?.id)
        XCTAssertTrue(presentation.takeWindowRevealRequest(in: firstSnapshot))
        XCTAssertFalse(presentation.takeWindowRevealRequest(in: firstSnapshot), "Hiding during a notice must be respected")

        presentation.observe(both, now: now.addingTimeInterval(1))
        XCTAssertFalse(presentation.takeWindowRevealRequest(in: both), "Snapshots cannot re-open the same notice")
        XCTAssertTrue(presentation.acknowledge(firstID, in: both))
        XCTAssertTrue(presentation.takeWindowRevealRequest(in: both), "The next queued notice must reveal a hidden window")
        XCTAssertFalse(presentation.takeWindowRevealRequest(in: both))

        let secondID = try XCTUnwrap(presentation.current?.id)
        XCTAssertTrue(presentation.acknowledge(secondID, in: both))
        XCTAssertFalse(presentation.takeWindowRevealRequest(in: both))
        let firstAgain = session(first.id, state: .done, at: now.addingTimeInterval(11))
        let nextTurn = snapshot([firstAgain])
        presentation.observe(nextTurn, now: now.addingTimeInterval(11))
        XCTAssertTrue(presentation.takeWindowRevealRequest(in: nextTurn), "A new completion of the same session is a new notice")
    }

    func testAnyPendingErrorTakesPriorityAndKeepsItsAcknowledgementIdentity() throws {
        let completed = session("codex:completed", state: .done)
        var failed = session("codex:failed", state: .error)
        failed.hasPendingError = true
        failed.pendingErrorID = UUID()
        failed.pendingErrorMessage = "provider failed"
        failed.waitingText = "provider failed"
        var presentation = CompletionPresentation()
        let initial = snapshot([completed])
        presentation.observe(initial, now: now)
        let completedID = try XCTUnwrap(presentation.current?.id)
        XCTAssertTrue(presentation.takeWindowRevealRequest(in: initial))

        let withError = snapshot([completed, failed], primary: failed)
        presentation.observe(withError, now: now.addingTimeInterval(1))
        presentation.observe(withError, now: now.addingTimeInterval(3_600))
        XCTAssertEqual(presentation.current?.id, completedID, "An error must retain the unacknowledged completion")
        XCTAssertNil(presentation.visibleNotice(in: withError))
        XCTAssertFalse(presentation.takeWindowRevealRequest(in: withError))
        XCTAssertFalse(presentation.acknowledge(completedID, in: withError), "A covered completion cannot be confirmed")
        XCTAssertEqual(presentation.renderingSnapshot(from: withError), withError)
        let focused = try XCTUnwrap(AppController.errorToAcknowledge(for: .bubble, in: withError))
        XCTAssertEqual(focused.id, failed.id)
        XCTAssertEqual(focused.pendingErrorID, failed.pendingErrorID)
        XCTAssertTrue(withError.sessions[1].hasPendingError)

        let errorCleared = snapshot([session(completed.id, state: .idle)])
        presentation.observe(errorCleared, now: now.addingTimeInterval(3_601))
        XCTAssertEqual(presentation.current?.session.id, completed.id)
        XCTAssertEqual(presentation.renderingSnapshot(from: errorCleared).state, .done)
        XCTAssertFalse(presentation.takeWindowRevealRequest(in: errorCleared), "Resuming the same notice must not override hiding")
    }

    func testWaitingSessionPendingErrorAlsoPreventsTheCompletionOverlay() {
        let completed = session("codex:completed", state: .done)
        var waiting = session("codex:waiting", state: .waitingApproval)
        waiting.hasPendingError = true
        waiting.pendingErrorID = UUID()
        waiting.waitingText = "Approve tool"
        let original = snapshot([completed, waiting], primary: waiting)
        var presentation = CompletionPresentation()
        presentation.observe(original, now: now)
        XCTAssertNil(presentation.current)
        XCTAssertEqual(presentation.pending.map(\.session.id), [completed.id])
        XCTAssertEqual(presentation.renderingSnapshot(from: original), original)

        let cleared = snapshot([session(completed.id, state: .idle)])
        presentation.observe(cleared, now: now.addingTimeInterval(3_600))
        XCTAssertEqual(presentation.current?.session.id, completed.id)
        XCTAssertTrue(presentation.takeWindowRevealRequest(in: cleared), "The first display after an error must reveal the window")
    }

    func testAcknowledgementRestoresLatestActivityWithoutAnotherSnapshot() throws {
        let completed = session("codex:completed", state: .done)
        let working = session("codex:working", state: .thinking)
        var presentation = CompletionPresentation()
        presentation.observe(snapshot([completed, working], primary: working), now: now)
        let latest = snapshot([session(completed.id, state: .idle), working], primary: working)
        presentation.observe(latest, now: now.addingTimeInterval(3))
        XCTAssertEqual(presentation.renderingSnapshot(from: latest).state, .done)

        let id = try XCTUnwrap(presentation.current?.id)
        XCTAssertTrue(presentation.acknowledge(id, in: latest))
        XCTAssertEqual(presentation.renderingSnapshot(from: latest), latest)
    }

    func testClickSuppressesRawDoneBubbleBeforeTheCoreHoldEnds() throws {
        let completed = session("codex:completed", state: .done)
        let original = snapshot([completed])
        var presentation = CompletionPresentation()
        presentation.observe(original, now: now)
        let id = try XCTUnwrap(presentation.current?.id)
        XCTAssertTrue(presentation.acknowledge(id, in: original))

        let displayed = presentation.renderingSnapshot(from: original)
        XCTAssertEqual(displayed.state, .idle)
        XCTAssertNil(BubbleLayer.makeContent(for: VisualState.from(displayed.state, waitingFor: 0), snapshot: displayed))
        XCTAssertEqual(displayed.sessions, original.sessions)
        XCTAssertEqual(original.state, .done)
        XCTAssertEqual(original.primary, completed)
        presentation.observe(original, now: now.addingTimeInterval(1))
        XCTAssertEqual(presentation.renderingSnapshot(from: original), displayed)
    }

    func testNewTurnOfTheSameSessionQueuesWhileThePreviousCompletionIsUnread() throws {
        let first = session("codex:repeated", state: .done)
        let second = session(first.id, state: .done, at: now.addingTimeInterval(3))
        var presentation = CompletionPresentation()
        presentation.observe(snapshot([first]), now: now)
        let firstID = try XCTUnwrap(presentation.current?.id)
        let latest = snapshot([second])
        presentation.observe(latest, now: now.addingTimeInterval(3))
        XCTAssertEqual(presentation.current?.id, firstID)
        XCTAssertEqual(presentation.pending.first?.session.stateSince, second.stateSince)
        XCTAssertTrue(presentation.acknowledge(firstID, in: latest))
        XCTAssertEqual(presentation.current?.session.stateSince, second.stateSince)
    }

    func testSilenceAndIdleAreNotCompletionSignals() {
        var presentation = CompletionPresentation()
        presentation.observe(snapshot([session("codex:quiet", state: .thinking)]), now: now)
        presentation.observe(snapshot([session("codex:quiet", state: .idle)]), now: now.addingTimeInterval(90))
        XCTAssertNil(presentation.current)
        XCTAssertTrue(presentation.pending.isEmpty)
    }

    func testFullQueueAndLongErrorPauseDoNotEvictUnreadCompletions() throws {
        let first = session("codex:first", state: .done)
        var presentation = CompletionPresentation()
        presentation.observe(snapshot([first]), now: now)
        let firstID = try XCTUnwrap(presentation.current?.id)
        var failed = session("codex:error", state: .error)
        failed.hasPendingError = true
        failed.pendingErrorID = UUID()
        let completed = (0..<(CompletionPresentation.queueLimit + 3)).map {
            session("codex:session-\($0)", state: .done)
        }
        let original = snapshot([first] + completed + [failed], primary: failed)
        presentation.observe(original, now: now)
        XCTAssertEqual(presentation.current?.id, firstID)
        XCTAssertEqual(presentation.pending.count, CompletionPresentation.queueLimit - 1)
        presentation.observe(original, now: now.addingTimeInterval(3_600))
        XCTAssertEqual(presentation.current?.id, firstID)
        XCTAssertEqual(presentation.pending.map(\.session.id), Array(completed.prefix(CompletionPresentation.queueLimit - 1)).map(\.id))

        let clear = snapshot([])
        presentation.observe(clear, now: now.addingTimeInterval(3_601))
        XCTAssertEqual(presentation.visibleNotice(in: clear)?.id, firstID)
        XCTAssertTrue(presentation.acknowledge(firstID, in: clear))
        let previouslyUnaccepted = completed[CompletionPresentation.queueLimit - 1]
        presentation.observe(snapshot([previouslyUnaccepted]), now: now.addingTimeInterval(3_602))
        XCTAssertEqual(presentation.pending.last?.session.id, previouslyUnaccepted.id,
                       "Capacity rejection must not mark a notice as seen")

        var acknowledgedSessions = [first.id]
        while let current = presentation.current {
            acknowledgedSessions.append(current.session.id)
            XCTAssertTrue(presentation.acknowledge(current.id, in: clear))
        }
        XCTAssertEqual(acknowledgedSessions, [first.id] + completed.prefix(CompletionPresentation.queueLimit).map(\.id))
        XCTAssertTrue(presentation.pending.isEmpty)
    }
}
