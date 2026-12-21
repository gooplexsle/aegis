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

    func testSuccessfulModelRequestRetryDiscardsProvisionalFailures() async {
        await send(.modelRequestStart(requestID: "request-1", attempt: 1), seq: 100)
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "provider timeout"),
                   seq: 200, key: "request-1:1")
        let firstFailure = await store.current
        XCTAssertEqual(firstFailure.state, .thinking)
        XCTAssertFalse(firstFailure.primary?.hasPendingError ?? true)
        XCTAssertTrue(firstFailure.errorRecords.isEmpty)

        await send(.modelRequestStart(requestID: "request-1", attempt: 2), seq: 300)
        let retrying = await store.current
        XCTAssertEqual(retrying.state, .thinking)
        XCTAssertEqual(retrying.primary?.activeModelRequestAttempt, 2)
        XCTAssertFalse(retrying.primary?.hasPendingError ?? true)

        await send(.modelRequestResult(requestID: "request-1", attempt: 2, status: "failed",
                                       error: "retry failed"),
                   seq: 400, key: "request-1:2")
        let failedAgain = await store.current
        XCTAssertEqual(failedAgain.state, .thinking)
        XCTAssertFalse(failedAgain.primary?.hasPendingError ?? true)
        XCTAssertTrue(failedAgain.errorRecords.isEmpty)

        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "completed",
                                       error: nil),
                   seq: 500, key: "request-1:1:late-completion")
        let afterOlderCompletion = await store.current
        XCTAssertEqual(afterOlderCompletion.state, .thinking, "An older attempt must not change the retry candidate")
        XCTAssertFalse(afterOlderCompletion.primary?.hasPendingError ?? true)

        await send(.modelRequestStart(requestID: "request-1", attempt: 3), seq: 600)
        await send(.modelRequestResult(requestID: "request-1", attempt: 3, status: "completed",
                                       error: nil),
                   seq: 700, key: "request-1:3:completion")
        await send(.stop, seq: 800, key: "request-1:stop")
        let successful = await store.current
        XCTAssertEqual(successful.state, .done)
        XCTAssertFalse(successful.primary?.hasPendingError ?? true,
                       "A successful retry discards earlier provisional failures")
        XCTAssertTrue(successful.errorRecords.isEmpty)

        let cancelledStore = StateStore()
        await cancelledStore.ingest(PetEvent(sessionID: "codex:cancelled",
                                             kind: .modelRequestResult(requestID: "cancelled-request", attempt: 1,
                                                                       status: "failed", error: "first failure"),
                                             dedupeKey: "cancelled:1"))
        await cancelledStore.ingest(PetEvent(sessionID: "codex:cancelled",
                                             kind: .modelRequestStart(requestID: "cancelled-request", attempt: 2)))
        await cancelledStore.ingest(PetEvent(sessionID: "codex:cancelled",
                                             kind: .modelRequestResult(requestID: "cancelled-request", attempt: 2,
                                                                       status: "cancelled", error: nil),
                                             dedupeKey: "cancelled:2"))
        await cancelledStore.ingest(PetEvent(sessionID: "codex:cancelled", kind: .stop))
        let cancelled = await cancelledStore.current
        XCTAssertFalse(cancelled.primary?.hasPendingError ?? true,
                       "A cancelled retry discards an earlier provisional failure")
        XCTAssertTrue(cancelled.errorRecords.isEmpty)
    }

    func testNewExplicitErrorDiscardsOlderProvisionalModelFailure() async {
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "older provider failure"), key: "request-1:1")
        await send(.errorObserved(message: "explicit runtime error", tool: nil), key: "explicit-error")

        let explicit = await store.current
        XCTAssertTrue(explicit.primary?.pendingErrorMessage?.contains("explicit runtime error") == true)
        XCTAssertEqual(explicit.errorRecords.count, 1)
        XCTAssertTrue(explicit.errorRecords.first?.message.contains("explicit runtime error") == true)

        await send(.stop, key: "request-1:stop")
        let ended = await store.current
        XCTAssertTrue(ended.primary?.pendingErrorMessage?.contains("explicit runtime error") == true)
        XCTAssertEqual(ended.errorRecords.count, 1)
        XCTAssertTrue(ended.errorRecords.first?.message.contains("older provider failure") == false)
    }

    func testInactivityTimeoutFinalizesOnlyTheLastModelFailureOnce() async throws {
        var rules = StateRules()
        rules.inactivityTimeout = 10
        let timeoutClock = FakeClock()
        let timeoutStore = StateStore(rules: rules, now: { timeoutClock.now })
        await timeoutStore.ingest(PetEvent(sessionID: "codex:timeout",
                                           kind: .modelRequestStart(requestID: "request-1", attempt: 1)))
        await timeoutStore.ingest(PetEvent(sessionID: "codex:timeout",
                                           kind: .modelRequestResult(requestID: "request-1", attempt: 1,
                                                                     status: "failed", error: "first failure"),
                                           dedupeKey: "timeout:1"))
        await timeoutStore.ingest(PetEvent(sessionID: "codex:timeout",
                                           kind: .modelRequestStart(requestID: "request-1", attempt: 2)))
        await timeoutStore.ingest(PetEvent(sessionID: "codex:timeout",
                                           kind: .modelRequestResult(requestID: "request-1", attempt: 2,
                                                                     status: "failed", error: "last failure"),
                                           dedupeKey: "timeout:2"))

        let provisional = await timeoutStore.current
        XCTAssertTrue(provisional.errorRecords.isEmpty)
        XCTAssertFalse(provisional.primary?.hasPendingError ?? true)

        timeoutClock.advance(11)
        await timeoutStore.tick()
        let finalized = await timeoutStore.current
        XCTAssertEqual(finalized.errorRecords.count, 1)
        XCTAssertTrue(finalized.errorRecords.first?.message.contains("last failure") == true)
        XCTAssertFalse(finalized.errorRecords.first?.message.contains("first failure") == true)
        XCTAssertTrue(finalized.primary?.hasPendingError ?? false)

        await timeoutStore.tick()
        let repeated = await timeoutStore.current
        XCTAssertEqual(repeated.errorRecords, finalized.errorRecords)
        XCTAssertEqual(repeated.primary?.pendingErrorID, finalized.primary?.pendingErrorID)
    }

    func testActiveRetryExceedingInactivityTimeoutCanSucceedWithoutAnError() async {
        var rules = StateRules()
        rules.inactivityTimeout = 10
        let timeoutClock = FakeClock()
        let timeoutStore = StateStore(rules: rules, now: { timeoutClock.now })
        await timeoutStore.ingest(PetEvent(sessionID: "codex:long-retry",
                                           kind: .modelRequestStart(requestID: "request-1", attempt: 1)))
        await timeoutStore.ingest(PetEvent(sessionID: "codex:long-retry",
                                           kind: .modelRequestResult(requestID: "request-1", attempt: 1,
                                                                     status: "failed", error: "first failure"),
                                           dedupeKey: "long-retry:1"))
        await timeoutStore.ingest(PetEvent(sessionID: "codex:long-retry",
                                           kind: .modelRequestStart(requestID: "request-1", attempt: 2)))

        timeoutClock.advance(30)
        await timeoutStore.tick()
        let stillRetrying = await timeoutStore.current
        XCTAssertEqual(stillRetrying.primary?.activeModelRequestID, "request-1")
        XCTAssertEqual(stillRetrying.primary?.activeModelRequestAttempt, 2)
        XCTAssertTrue(stillRetrying.errorRecords.isEmpty)
        XCTAssertFalse(stillRetrying.primary?.hasPendingError ?? true)

        await timeoutStore.ingest(PetEvent(sessionID: "codex:long-retry",
                                           kind: .modelRequestResult(requestID: "request-1", attempt: 2,
                                                                     status: "completed", error: nil),
                                           dedupeKey: "long-retry:2"))
        timeoutClock.advance(11)
        await timeoutStore.tick()
        let succeeded = await timeoutStore.current
        XCTAssertTrue(succeeded.errorRecords.isEmpty)
        XCTAssertFalse(succeeded.primary?.hasPendingError ?? true)
    }

    func testInterruptAndNewPromptDiscardProvisionalFailures() async {
        for (sessionID, endingEvent) in [("codex:interrupt", PetEventKind.interrupt),
                                         ("codex:prompt", PetEventKind.promptSubmit)] {
            let isolatedStore = StateStore()
            await isolatedStore.ingest(PetEvent(sessionID: sessionID,
                                                kind: .modelRequestResult(requestID: "request-1", attempt: 1,
                                                                          status: "failed", error: "old failure"),
                                                dedupeKey: "\(sessionID):failure"))
            await isolatedStore.ingest(PetEvent(sessionID: sessionID, kind: endingEvent))
            await isolatedStore.ingest(PetEvent(sessionID: sessionID, kind: .stop))

            let ended = await isolatedStore.current
            XCTAssertTrue(ended.errorRecords.isEmpty, "\(endingEvent.name) must discard a provisional failure")
            XCTAssertFalse(ended.sessions.first?.hasPendingError ?? true)
        }
    }

    func testModelRetryOnlyFinalFailureIsEligibleForSystemNotification() async throws {
        await send(.modelRequestStart(requestID: "request-1", attempt: 1))
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "first provider error"), key: "request-1:1")
        let firstSnapshot = await store.current
        let first = try XCTUnwrap(firstSnapshot.primary)
        XCTAssertFalse(first.hasPendingError)
        XCTAssertTrue(firstSnapshot.errorRecords.isEmpty)

        await send(.modelRequestStart(requestID: "request-1", attempt: 2))
        await send(.modelRequestResult(requestID: "request-1", attempt: 2, status: "failed",
                                       error: "last provider error"), key: "request-1:2")
        let retrySnapshot = await store.current
        let retry = try XCTUnwrap(retrySnapshot.primary)
        XCTAssertFalse(retry.hasPendingError)
        XCTAssertTrue(retrySnapshot.errorRecords.isEmpty)

        await send(.stop, key: "request-1:stop")
        let finalSnapshot = await store.current
        let final = try XCTUnwrap(finalSnapshot.primary)
        XCTAssertTrue(final.hasPendingError)
        XCTAssertTrue(final.pendingErrorMessage?.contains("第 2 次") == true)
        XCTAssertTrue(final.pendingErrorMessage?.contains("last provider error") == true)
        XCTAssertEqual(finalSnapshot.errorRecords.count, 1)

        let sessionEndStore = StateStore()
        await sessionEndStore.ingest(PetEvent(sessionID: "codex:ended",
                                              kind: .modelRequestResult(requestID: "ended-request", attempt: 1,
                                                                        status: "failed", error: "ended failure"),
                                              dedupeKey: "ended:1"))
        let beforeSessionEnd = await sessionEndStore.current
        XCTAssertTrue(beforeSessionEnd.errorRecords.isEmpty)
        await sessionEndStore.ingest(PetEvent(sessionID: "codex:ended", kind: .sessionEnd))
        let ended = await sessionEndStore.current
        XCTAssertEqual(ended.errorRecords.count, 1)
        XCTAssertTrue(ended.primary?.pendingErrorMessage?.contains("ended failure") == true)
    }

    func testOutOfOrderModelRequestHooksCannotRestoreOldFailureOrActiveAttempt() async {
        await send(.modelRequestStart(requestID: "request-1", attempt: 1))
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "first failure"), key: "first-failure")
        await send(.modelRequestStart(requestID: "request-1", attempt: 2))

        let retrying = await store.current
        XCTAssertEqual(retrying.state, .thinking)
        XCTAssertEqual(retrying.primary?.activeModelRequestAttempt, 2)
        XCTAssertFalse(retrying.primary?.hasPendingError ?? true)

        // Sequence zero models missing transport timestamps; attempt numbers are
        // the only ordering information for asynchronous hook deliveries.
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "late failure"), key: "late-failure")
        let afterOldFailure = await store.current
        XCTAssertEqual(afterOldFailure.state, .thinking)
        XCTAssertEqual(afterOldFailure.primary?.activeModelRequestAttempt, 2)
        XCTAssertFalse(afterOldFailure.primary?.hasPendingError ?? true)
        XCTAssertTrue(afterOldFailure.errorRecords.isEmpty)

        await send(.modelRequestResult(requestID: "request-1", attempt: 2, status: "completed",
                                       error: nil))
        let completed = await store.current
        XCTAssertNil(completed.primary?.activeModelRequestID)
        XCTAssertFalse(completed.primary?.hasPendingError ?? true)

        // A terminal result wins over a late PreModelRequest for that attempt.
        await send(.modelRequestStart(requestID: "request-1", attempt: 2))
        let afterLateStart = await store.current
        XCTAssertNil(afterLateStart.primary?.activeModelRequestID)
        XCTAssertEqual(afterLateStart.primary?.activeModelRequestAttempt, 0)
        XCTAssertFalse(afterLateStart.primary?.hasPendingError ?? true)

        // Nor can an old failure arrive after the retry succeeded and reappear.
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "late failure replay"), key: "late-failure-replay")
        let afterReplay = await store.current
        XCTAssertFalse(afterReplay.primary?.hasPendingError ?? true)
        XCTAssertTrue(afterReplay.errorRecords.isEmpty)
    }

    func testRepeatedModelFailureCannotReappearAfterAcknowledgement() async throws {
        await send(.modelRequestStart(requestID: "request-1", attempt: 1))
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "provider timeout"), key: "first-failure")
        await send(.stop, key: "request-1:stop")
        try await acknowledge()

        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "provider timeout"), key: "duplicate-after-acknowledgement")
        let acknowledged = await store.current
        XCTAssertFalse(acknowledged.primary?.hasPendingError ?? true)
        XCTAssertNil(acknowledged.primary?.errorID)
    }

    func testSubagentStopFailureOnlyUpdatesLifecycleWithoutRecordingAnError() async {
        await send(.subagentStart(agentID: "agent-1", agentType: "worker"))
        await send(.subagentStop(agentID: "agent-1", agentType: "worker", failure: "subagent failed"),
                   key: "subagent-failure")

        let snapshot = await store.current
        XCTAssertTrue(snapshot.primary?.activeSubagents.isEmpty == true)
        XCTAssertFalse(snapshot.primary?.hasPendingError ?? true)
        XCTAssertTrue(snapshot.errorRecords.isEmpty)
        XCTAssertNotEqual(snapshot.state, .error)
    }

    func testObservedSubagentFailureDoesNotCreateSessionOrHistory() async {
        await observe(tool: ToolInfo(name: "Subagent", toolUseID: "agent-17"))

        let snapshot = await store.current
        XCTAssertTrue(snapshot.sessions.isEmpty)
        XCTAssertTrue(snapshot.errorRecords.isEmpty)
        XCTAssertNil(snapshot.primary)
    }

    func testSubagentFailureCannotReplaceParentErrorOrRequestState() async throws {
        await send(.modelRequestStart(requestID: "parent-request", attempt: 7))
        await send(.modelRequestResult(requestID: "parent-request", attempt: 7,
                                       status: "failed", error: "parent failure"))
        let before = await store.current
        XCTAssertFalse(before.primary?.hasPendingError ?? true)

        await send(.stop, key: "parent-request:stop")
        await send(.modelRequestStart(requestID: "parent-request", attempt: 8))
        let finalized = await store.current
        let parentID = try XCTUnwrap(finalized.primary?.pendingErrorID)

        clock.advance(4)
        await observe(tool: ToolInfo(name: "Subagent", toolUseID: "agent-17"))
        let ignored = await store.current
        XCTAssertEqual(ignored, finalized, "Ignored child failures cannot mutate parent activity or history")

        await send(.subagentStop(agentID: "agent-17", agentType: "reviewer", failure: "child failure"))
        let stopped = await store.current
        XCTAssertEqual(stopped.primary?.pendingErrorID, parentID)
        XCTAssertEqual(stopped.primary?.pendingErrorMessage, finalized.primary?.pendingErrorMessage)
        XCTAssertEqual(stopped.primary?.activeModelRequestID, "parent-request")
        XCTAssertEqual(stopped.primary?.activeModelRequestAttempt, 8)
        XCTAssertEqual(stopped.errorRecords, finalized.errorRecords)
    }

    func testFinalModelFailureDoesNotEmitTurnCompletion() async throws {
        await send(.modelRequestResult(requestID: "request-1", attempt: 1, status: "failed",
                                       error: "provider timeout"), key: "request-1:1")
        let provisional = await store.current
        XCTAssertFalse(provisional.primary?.hasPendingError ?? true)
        XCTAssertTrue(provisional.errorRecords.isEmpty)

        clock.advance(1)
        await send(.stop, seq: 200, key: "stop:turn-1")
        await send(.stop, seq: 201, key: "stop:duplicate")
        let stopped = await store.current
        let errorID = try XCTUnwrap(stopped.primary?.pendingErrorID)
        XCTAssertTrue(stopped.primary?.hasPendingError ?? false)
        XCTAssertNil(stopped.primary?.lastCompletedTurnAt)
        XCTAssertEqual(stopped.primary?.state, .error)

        clock.advance(3)
        await store.tick()
        let retainedFailure = await store.current
        XCTAssertEqual(retainedFailure.primary?.state, .error)
        XCTAssertTrue(retainedFailure.primary?.hasPendingError ?? false)
        XCTAssertNil(retainedFailure.primary?.lastCompletedTurnAt)

        await store.acknowledgeError(sessionID: "codex:s1", errorID: errorID)
        let acknowledged = await store.current
        XCTAssertFalse(acknowledged.primary?.hasPendingError ?? true)
        XCTAssertNil(acknowledged.primary?.lastCompletedTurnAt)
    }

    func testNewRequestFailureReplacesAnOlderRequestAlertRegardlessOfAttemptNumber() async throws {
        await send(.modelRequestResult(requestID: "request-old", attempt: 5, status: "failed",
                                       error: "older failure"), seq: 100, key: "old:5")
        let oldCandidate = await store.current
        XCTAssertFalse(oldCandidate.primary?.hasPendingError ?? true)

        await send(.modelRequestResult(requestID: "request-new", attempt: 1, status: "failed",
                                       error: "newer failure"), seq: 200, key: "new:1")
        let newCandidate = await store.current
        XCTAssertFalse(newCandidate.primary?.hasPendingError ?? true)

        await send(.modelRequestResult(requestID: "request-old", attempt: 5, status: "completed",
                                       error: nil), seq: 300, key: "old:5:completion")
        await send(.stop, seq: 400, key: "stop:newer-turn")
        let finalized = await store.current
        XCTAssertTrue(finalized.primary?.hasPendingError ?? false)
        XCTAssertTrue(finalized.primary?.pendingErrorMessage?.contains("newer failure") == true)
        XCTAssertFalse(finalized.primary?.pendingErrorMessage?.contains("older failure") == true)
        XCTAssertEqual(finalized.errorRecords.count, 1)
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

    func testSubagentStopDoesNotAdvanceParentSequenceOrOverwriteMetadata() async throws {
        await send(.subagentStart(agentID: "agent-1", agentType: "worker"), seq: 80, key: "start-agent")
        await send(.modelRequestStart(requestID: "parent-request", attempt: 1), seq: 100,
                   key: "parent-request-start")
        let beforeStopSnapshot = await store.current
        let beforeStop = try XCTUnwrap(beforeStopSnapshot.primary)
        let stop = PetEvent(sessionID: "codex:s1", seq: 300,
                            kind: .subagentStop(agentID: "agent-1", agentType: "worker", failure: nil),
                            cwd: "/tmp/child-project",
                            terminal: TerminalIdentity(termProgram: "ChildTerminal"),
                            dedupeKey: "stop-agent")

        clock.advance(1)
        await store.ingest(stop)
        let afterStopSnapshot = await store.current
        let afterStop = try XCTUnwrap(afterStopSnapshot.primary)
        XCTAssertEqual(afterStop.activeSubagents, [:])
        XCTAssertEqual(afterStop.cwd, beforeStop.cwd)
        XCTAssertEqual(afterStop.terminal, beforeStop.terminal)
        XCTAssertEqual(afterStop.lastEventAt, beforeStop.lastEventAt)
        XCTAssertEqual(afterStop.stateSince, beforeStop.stateSince)
        XCTAssertEqual(afterStop.recent, beforeStop.recent)
        XCTAssertEqual(afterStop.activeModelRequestID, "parent-request")

        await send(.modelRequestResult(requestID: "parent-request", attempt: 1,
                                       status: "failed", error: "parent request failed"),
                   seq: 200, key: "parent-request-result")
        await send(.stop, seq: 350, key: "parent-stop")
        let afterMainFailureSnapshot = await store.current
        let afterMainFailure = try XCTUnwrap(afterMainFailureSnapshot.primary)
        XCTAssertTrue(afterMainFailure.hasPendingError)
        XCTAssertTrue(afterMainFailure.pendingErrorMessage?.contains("parent request failed") == true)

        await send(.subagentStart(agentID: "agent-1", agentType: "worker"), seq: 400,
                   key: "restart-agent")
        await store.ingest(stop)
        let afterDuplicateStopSnapshot = await store.current
        let afterDuplicateStop = try XCTUnwrap(afterDuplicateStopSnapshot.primary)
        XCTAssertEqual(afterDuplicateStop.activeSubagents, ["agent-1": "worker"])
        XCTAssertTrue(afterDuplicateStop.hasPendingError)
    }

    func testUnknownSubagentStopDoesNotMutateOrCreateSession() async throws {
        await send(.sessionStart, seq: 100, key: "parent-start")
        let beforeStopSnapshot = await store.current
        let beforeStop = try XCTUnwrap(beforeStopSnapshot.primary)
        await store.ingest(PetEvent(sessionID: "codex:s1", seq: 300,
                                    kind: .subagentStop(agentID: "missing-agent", agentType: "worker", failure: nil),
                                    cwd: "/tmp/child-project", dedupeKey: "unknown-stop"))

        let afterUnknownStopSnapshot = await store.current
        let afterUnknownStop = try XCTUnwrap(afterUnknownStopSnapshot.primary)
        XCTAssertEqual(afterUnknownStop.cwd, beforeStop.cwd)
        XCTAssertEqual(afterUnknownStop.lastEventAt, beforeStop.lastEventAt)
        XCTAssertEqual(afterUnknownStop.recent, beforeStop.recent)

        await send(.promptSubmit, seq: 200, key: "parent-prompt")
        let afterParentEvent = await store.current
        XCTAssertEqual(afterParentEvent.primary?.state, .thinking)
        XCTAssertEqual(afterParentEvent.sessions.map(\.id), ["codex:s1"])

        await store.ingest(PetEvent(sessionID: "codex:orphan", seq: 400,
                                    kind: .subagentStop(agentID: "missing-agent", agentType: "worker", failure: nil),
                                    cwd: "/tmp/orphan-project", dedupeKey: "orphan-stop"))
        let afterOrphanStop = await store.current
        XCTAssertEqual(afterOrphanStop.sessions.map(\.id), ["codex:s1"])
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
