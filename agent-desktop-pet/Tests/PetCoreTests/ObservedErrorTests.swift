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
