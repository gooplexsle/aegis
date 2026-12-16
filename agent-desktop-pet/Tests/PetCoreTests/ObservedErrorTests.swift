import XCTest
@testable import PetCore

final class ObservedErrorTests: XCTestCase {
    private var clock: FakeClock!
    private var store: StateStore!

    override func setUp() {
        clock = FakeClock()
        let clock = clock!
        store = StateStore(now: { clock.now })
    }

    private func send(_ kind: PetEventKind, session: String = "codex:s1", seq: UInt64 = 0,
                      key: String? = nil) async {
        await store.ingest(PetEvent(sessionID: session, seq: seq, kind: kind,
                                   cwd: "/tmp/project", dedupeKey: key))
    }

    private func observe(key: String = "rollout:call-1", tool: ToolInfo? = nil) async {
        await send(.errorObserved(message: "Tool failed", tool: tool), key: key)
    }

    private func acknowledge() async throws {
        let snapshot = await store.current
        let session = try XCTUnwrap(snapshot.primary)
        let errorID = try XCTUnwrap(session.errorID)
        await store.acknowledgeError(sessionID: session.id, errorID: errorID)
    }

    func testLateErrorPreservesNewToolAndOpenCalls() async throws {
        let currentTool = ToolInfo(name: "exec_command", summary: "current command", toolUseID: "current")
        let failedTool = ToolInfo(name: "exec_command", summary: "previous command", toolUseID: "previous")
        await send(.toolStart(currentTool), seq: 200)
        await send(.toolStart(ToolInfo(name: "Read", toolUseID: "parallel")), seq: 201)
        await send(.toolStart(currentTool), seq: 202)
        await observe(tool: failedTool)

        let error = await store.current
        XCTAssertEqual(error.state, .error)
        XCTAssertEqual(error.primary?.tool, failedTool)

        try await acknowledge()
        let running = await store.current
        XCTAssertEqual(running.state, .toolRunning)
        XCTAssertEqual(running.primary?.tool, currentTool)

        await send(.toolEnd(toolUseID: "parallel"), seq: 203)
        clock.advance(1)
        await store.tick()
        let stillRunning = await store.current
        XCTAssertEqual(stillRunning.state, .toolRunning, "The observed error must not close the current call")
        await send(.toolEnd(toolUseID: "current"), seq: 204)
        clock.advance(1)
        await store.tick()
        let finishedTools = await store.current
        XCTAssertEqual(finishedTools.state, .thinking)
    }

    func testNewPromptDoesNotClearAnObservedError() async {
        await send(.promptSubmit, seq: 100)
        await send(.errorObserved(message: "Tool failed", tool: nil), seq: 200, key: "error-1")
        let failed = await store.current
        XCTAssertEqual(failed.state, .error)
        XCTAssertTrue(failed.primary?.hasPendingError == true)

        await send(.promptSubmit, seq: 300)
        let stillFailed = await store.current
        XCTAssertEqual(stillFailed.state, .error)
        XCTAssertTrue(stillFailed.primary?.hasPendingError == true)
    }

    func testModelRequestRetryKeepsFailureVisibleUntilAcknowledged() async throws {
        await send(.modelRequestStart(requestID: "request-1", attempt: 1), seq: 100)
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "provider timeout"),
                   seq: 200, key: "request-1:1")
        let firstFailure = await store.current
        XCTAssertEqual(firstFailure.state, .error)

        await send(.modelRequestStart(requestID: "request-1", attempt: 2), seq: 300)
        let retrying = await store.current
        XCTAssertEqual(retrying.state, .error)
        XCTAssertEqual(retrying.primary?.activeModelRequestAttempt, 2)
        XCTAssertTrue(retrying.primary?.hasPendingError ?? false)

        await send(.modelRequestResult(requestID: "request-1", attempt: 2, status: "failed",
                                       error: "retry failed"),
                   seq: 400, key: "request-1:2")
        let failedAgain = await store.current
        XCTAssertEqual(failedAgain.state, .error)
        XCTAssertTrue(failedAgain.primary?.pendingErrorMessage?.contains("第 2 次") == true)

        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "completed",
                                       error: nil),
                   seq: 500, key: "request-1:1:late-completion")
        let afterOlderCompletion = await store.current
        XCTAssertEqual(afterOlderCompletion.state, .error, "An older attempt must not clear a newer failure")

        await send(.modelRequestStart(requestID: "request-1", attempt: 3), seq: 600)
        await send(.modelRequestResult(requestID: "request-1", attempt: 3, status: "completed",
                                       error: nil),
                   seq: 700, key: "request-1:3:completion")
        let stillVisible = await store.current
        XCTAssertEqual(stillVisible.state, .error)
        XCTAssertTrue(stillVisible.primary?.hasPendingError ?? false,
                      "A later success cannot dismiss an unread failure")

        let errorID = try XCTUnwrap(stillVisible.primary?.pendingErrorID)
        await store.acknowledgeError(sessionID: "codex:s1", errorID: errorID)
        let acknowledged = await store.current
        XCTAssertEqual(acknowledged.state, .thinking)
        XCTAssertFalse(acknowledged.primary?.hasPendingError ?? true)
    }

    func testOutOfOrderModelRequestHooksCannotRestoreOldFailureOrActiveAttempt() async {
        await send(.modelRequestStart(requestID: "request-1", attempt: 1))
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "first failure"), key: "first-failure")
        await send(.modelRequestStart(requestID: "request-1", attempt: 2))

        let retrying = await store.current
        XCTAssertEqual(retrying.state, .error)
        XCTAssertEqual(retrying.primary?.activeModelRequestAttempt, 2)
        XCTAssertTrue(retrying.primary?.hasPendingError ?? false)

        // Sequence zero models missing transport timestamps; attempt numbers are
        // the only ordering information for asynchronous hook deliveries.
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "late failure"), key: "late-failure")
        let afterOldFailure = await store.current
        XCTAssertEqual(afterOldFailure.state, .error)
        XCTAssertEqual(afterOldFailure.primary?.activeModelRequestAttempt, 2)
        XCTAssertTrue(afterOldFailure.primary?.hasPendingError ?? false)

        await send(.modelRequestResult(requestID: "request-1", attempt: 2, status: "completed",
                                       error: nil))
        let completed = await store.current
        XCTAssertNil(completed.primary?.activeModelRequestID)
        XCTAssertTrue(completed.primary?.hasPendingError ?? false)

        // A terminal result wins over a late PreModelRequest for that attempt.
        await send(.modelRequestStart(requestID: "request-1", attempt: 2))
        let afterLateStart = await store.current
        XCTAssertNil(afterLateStart.primary?.activeModelRequestID)
        XCTAssertEqual(afterLateStart.primary?.activeModelRequestAttempt, 0)
        XCTAssertTrue(afterLateStart.primary?.hasPendingError ?? false)

        // Nor can an old failure arrive after the retry succeeded and reappear.
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "late failure replay"), key: "late-failure-replay")
        let afterReplay = await store.current
        XCTAssertTrue(afterReplay.primary?.hasPendingError ?? false)
    }

    func testRepeatedModelFailureCannotReappearAfterAcknowledgement() async throws {
        await send(.modelRequestStart(requestID: "request-1", attempt: 1))
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "provider timeout"), key: "first-failure")
        try await acknowledge()

        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "provider timeout"), key: "duplicate-after-acknowledgement")
        let acknowledged = await store.current
        XCTAssertFalse(acknowledged.primary?.hasPendingError ?? true)
        XCTAssertNil(acknowledged.primary?.errorID)
    }

    func testModelRequestCompletionDoesNotClearSubagentFailure() async {
        await send(.subagentStop(agentID: "agent-1", agentType: "worker", failure: "subagent failed"),
                   key: "subagent-failure")
        let subagentError = await store.current.primary?.errorID

        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "completed", error: nil),
                   key: "unrelated-request-completion")
        let retained = await store.current.primary
        XCTAssertEqual(retained?.errorID, subagentError)
        XCTAssertTrue(retained?.pendingErrorMessage?.contains("subagent failed") == true)
    }

    func testStopIsRecordedBehindStickyErrorAfterDoneHoldExpires() async throws {
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "provider timeout"), key: "request-1:1")
        let errorSnapshot = await store.current
        let errorID = try XCTUnwrap(errorSnapshot.primary?.pendingErrorID)

        clock.advance(1)
        let stoppedAt = clock.now
        await send(.stop, seq: 200, key: "stop:turn-1")
        let stopped = await store.current
        XCTAssertTrue(stopped.primary?.hasPendingError ?? false)
        XCTAssertEqual(stopped.primary?.lastCompletedTurnAt, stoppedAt)

        clock.advance(3)
        await store.tick()
        let afterDoneHold = await store.current
        XCTAssertEqual(afterDoneHold.primary?.state, .error)
        XCTAssertTrue(afterDoneHold.primary?.hasPendingError ?? false)
        XCTAssertEqual(afterDoneHold.primary?.lastCompletedTurnAt, stoppedAt,
                       "A sticky error overlay must not hide the independent Stop timestamp")

        await store.acknowledgeError(sessionID: "codex:s1", errorID: errorID)
        let acknowledged = await store.current
        XCTAssertFalse(acknowledged.primary?.hasPendingError ?? true)
        XCTAssertEqual(acknowledged.primary?.lastCompletedTurnAt, stoppedAt)
    }

    func testNewRequestFailureReplacesAnOlderRequestAlertRegardlessOfAttemptNumber() async throws {
        await send(.modelRequestResult(requestID: "request-old", attempt: 5, status: "failed",
                                       error: "older failure"), seq: 100, key: "old:5")
        let oldAlert = await store.current.primary
        let oldErrorID = try XCTUnwrap(oldAlert?.errorID)

        await send(.modelRequestResult(requestID: "request-new", attempt: 1, status: "failed",
                                       error: "newer failure"), seq: 200, key: "new:1")
        let newAlert = await store.current.primary
        XCTAssertNotEqual(newAlert?.errorID, oldErrorID)
        XCTAssertTrue(newAlert?.pendingErrorMessage?.contains("newer failure") == true)

        await send(.modelRequestResult(requestID: "request-old", attempt: 5, status: "completed",
                                       error: nil), seq: 300, key: "old:5:completion")
        let retained = await store.current.primary
        XCTAssertEqual(retained?.errorID, newAlert?.errorID)
        XCTAssertTrue(retained?.pendingErrorMessage?.contains("newer failure") == true)
    }

    func testSubagentLifecycleTracksConcurrentAgentsAndRemovesStoppedAgent() async {
        await send(.subagentStart(agentID: "agent-a", agentType: "worker"), seq: 100, key: "start-a")
        await send(.subagentStart(agentID: "agent-b", agentType: "reviewer"), seq: 200, key: "start-b")
        let running = await store.current
        XCTAssertEqual(running.primary?.activeSubagents.count, 2)

        await send(.subagentStop(agentID: "agent-a", agentType: "worker", failure: nil),
                   seq: 300, key: "stop-a")
        let remaining = await store.current.primary?.activeSubagents
        XCTAssertEqual(remaining, ["agent-b": "reviewer"])
    }

    func testCompactionHooksShowAndClearCompactionIndicator() async {
        await send(.compactStart(trigger: "auto"), seq: 100, key: "compact-start")
        let compacting = await store.current
        XCTAssertEqual(compacting.primary?.compactingTrigger, "auto")

        await send(.compactEnd(trigger: "auto"), seq: 200, key: "compact-end")
        let compacted = await store.current
        XCTAssertNil(compacted.primary?.compactingTrigger)
    }

    func testInterruptClearsTransientModelSubagentAndCompactionActivity() async {
        await send(.modelRequestStart(requestID: "request-1", attempt: 2), seq: 100)
        await send(.subagentStart(agentID: "agent-1", agentType: "worker"), seq: 200)
        await send(.compactStart(trigger: "auto"), seq: 300)

        await send(.interrupt, seq: 400)
        let interrupted = await store.current.primary
        XCTAssertEqual(interrupted?.state, .idle)
        XCTAssertNil(interrupted?.activeModelRequestID)
        XCTAssertEqual(interrupted?.activeModelRequestAttempt, 0)
        XCTAssertTrue(interrupted?.activeSubagents.isEmpty == true)
        XCTAssertNil(interrupted?.compactingTrigger)
    }

    func testLateErrorAfterStopRevealsDoneAndPreservesCompletionTimer() async throws {
        await send(.promptSubmit, seq: 100)
        await send(.stop, seq: 200)
        clock.advance(1)
        await observe()
        let error = await store.current
        XCTAssertEqual(error.state, .error)

        try await acknowledge()
        let done = await store.current
        XCTAssertEqual(done.state, .done)
        clock.advance(1.6)
        await store.tick()
        let idle = await store.current
        XCTAssertEqual(idle.state, .idle, "The error must not restart the completion timer")
    }

    func testLateErrorDoesNotExtendInactivityTimeout() async throws {
        await send(.promptSubmit, seq: 100)
        let started = await store.current
        clock.advance(89)
        await observe()
        let error = await store.current
        XCTAssertEqual(error.state, .error)
        XCTAssertEqual(error.primary?.lastEventAt, started.primary?.lastEventAt)

        clock.advance(2)
        await store.tick()
        try await acknowledge()
        let idle = await store.current
        XCTAssertEqual(idle.state, .idle)
    }

    func testWaitingPriorityAndDetailsRemainUntilResolved() async throws {
        let permissionTool = ToolInfo(name: "exec_command", summary: "needs approval", toolUseID: "approval")
        await send(.permissionRequest(permissionTool), seq: 200)
        await observe(tool: ToolInfo(name: "Read", toolUseID: "old-call"))
        let approval = await store.current
        XCTAssertEqual(approval.state, .waitingApproval)
        XCTAssertEqual(approval.primary?.tool, permissionTool)
        XCTAssertEqual(approval.primary?.waitingText, "exec_command needs approval")
        XCTAssertNil(approval.primary?.errorID)

        await send(.askUser("Choose a branch"), seq: 201)
        let waiting = await store.current
        XCTAssertEqual(waiting.state, .waitingInput)
        XCTAssertEqual(waiting.primary?.waitingText, "Choose a branch")

        await send(.promptSubmit, seq: 202)
        let error = await store.current
        XCTAssertEqual(error.state, .error)
        XCTAssertEqual(error.primary?.waitingText, "Tool failed")
        try await acknowledge()
        let resumed = await store.current
        XCTAssertEqual(resumed.state, .thinking)
    }

    func testLateErrorRetainsEndedSessionWithoutResettingRemovalDeadline() async throws {
        await send(.sessionEnd, seq: 200)
        clock.advance(4)
        await observe()
        clock.advance(2)
        await store.tick()
        let retained = await store.current
        XCTAssertEqual(retained.state, .error)
        XCTAssertEqual(retained.sessions.count, 1)

        try await acknowledge()
        let removed = await store.current
        XCTAssertEqual(removed.state, .offline)
        XCTAssertTrue(removed.sessions.isEmpty, "The original removal deadline must remain in force")
    }

    func testRepeatedObservationAfterAcknowledgementDoesNotReappearButNewErrorDoes() async throws {
        await send(.stop, seq: 200)
        await observe()
        let original = await store.current
        try await acknowledge()
        await observe()
        let duplicate = await store.current
        XCTAssertEqual(duplicate.state, .done)
        XCTAssertNil(duplicate.primary?.errorID)

        await observe(key: "rollout:call-2")
        let renewed = await store.current
        XCTAssertEqual(renewed.state, .error)
        XCTAssertNotEqual(renewed.primary?.errorID, original.primary?.errorID)
    }

    func testObservedErrorDoesNotResetHookSequence() async throws {
        await send(.stop, seq: 200)
        await observe()
        try await acknowledge()
        await send(.promptSubmit, seq: 150)
        let snapshot = await store.current
        XCTAssertEqual(snapshot.state, .done)
    }

    func testObservedErrorWinsOverAnotherRunningSessionUntilAcknowledged() async throws {
        await send(.stop, seq: 200)
        await send(.toolStart(ToolInfo(name: "Read", toolUseID: "other-call")), session: "codex:s2", seq: 300)
        await observe()
        let error = await store.current
        XCTAssertEqual(error.state, .error)
        XCTAssertEqual(error.primary?.id, "codex:s1")

        try await acknowledge()
        let running = await store.current
        XCTAssertEqual(running.state, .toolRunning)
        XCTAssertEqual(running.primary?.id, "codex:s2")
    }
}
