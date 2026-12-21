import XCTest
@testable import PetCore

/// 可手动推进的时钟。
final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value += seconds; lock.unlock() }
}

final class StateStoreTests: XCTestCase {
    private var clock: FakeClock!
    private var store: StateStore!

    override func setUp() {
        clock = FakeClock()
        let clock = clock!
        store = StateStore(now: { clock.now })
    }

    private func send(_ kind: PetEventKind, session: String = "s1", seq: UInt64 = 0, key: String? = nil) async {
        await store.ingest(PetEvent(sessionID: session, seq: seq, kind: kind, cwd: "/tmp/\(session)", dedupeKey: key))
    }

    private func observeError(_ message: String, tool: ToolInfo? = nil, session: String = "s1",
                              seq: UInt64 = 0, key: String? = nil) async {
        let dedupeKey = key ?? "test-error:\(UUID().uuidString)"
        await send(.errorObserved(message: message, tool: tool), session: session, seq: seq, key: dedupeKey)
    }

    private func state(after seconds: TimeInterval = 0) async -> PetState {
        clock.advance(seconds)
        await store.tick()
        return await store.current.state
    }

    private func acknowledgeDisplayedError() async throws {
        let snapshot = await store.current
        let primary = try XCTUnwrap(snapshot.primary)
        let errorID = try XCTUnwrap(primary.errorID)
        await store.acknowledgeError(sessionID: primary.id, errorID: errorID)
    }

    func testUpgradeIsImmediate() async {
        await send(.sessionStart)
        await send(.promptSubmit)
        let tool = ToolInfo(name: "Bash", summary: "ls", toolUseID: "t1")
        await send(.toolStart(tool))
        await send(.permissionRequest(tool))
        let now = await state()
        XCTAssertEqual(now, .waitingApproval)
        let primary = await store.current.primary
        XCTAssertEqual(primary?.waitingText, "Bash ls")
    }

    func testDowngradeIsDebounced() async {
        await send(.sessionStart)
        await send(.toolStart(ToolInfo(name: "Read", toolUseID: "t1")))
        clock.advance(0.1)
        await send(.toolEnd(toolUseID: "t1"))
        // toolRunning 最短停留 0.5s，候选 thinking 需稳定 0.3s。
        let early = await state(after: 0.1)
        XCTAssertEqual(early, .toolRunning)
        let later = await state(after: 0.4)
        XCTAssertEqual(later, .thinking)
    }

    func testRapidToolsDoNotFlicker() async {
        await send(.sessionStart)
        var changes = 0
        var last = await store.current.state
        for index in 0..<10 {
            await send(.toolStart(ToolInfo(name: "Read", toolUseID: "t\(index)")))
            clock.advance(0.1)
            await send(.toolEnd(toolUseID: "t\(index)"))
            clock.advance(0.1)
            let current = await state()
            if current != last { changes += 1; last = current }
        }
        XCTAssertLessThanOrEqual(changes, 1)
    }

    func testInterruptReturnsToIdleImmediately() async {
        await send(.promptSubmit)
        await send(.toolStart(ToolInfo(name: "Bash", toolUseID: "t1")))
        await send(.toolStart(ToolInfo(name: "Read", toolUseID: "parallel")))
        let pulseBefore = await store.current.toolPulse
        await send(.interrupt)
        let interrupted = await store.current
        XCTAssertEqual(interrupted.state, .idle)
        XCTAssertEqual(interrupted.toolPulse, pulseBefore, "An interrupt is not a new tool event")

        await send(.toolStart(ToolInfo(name: "Read", toolUseID: "next")))
        await send(.toolEnd(toolUseID: "next"))
        let resumed = await state(after: 1)
        XCTAssertEqual(resumed, .thinking, "An interrupt must clear all previously open calls")
    }

    func testInactivityTimeoutWhenEscSkipsStop() async {
        await send(.promptSubmit)
        await send(.toolStart(ToolInfo(name: "Bash", toolUseID: "t1")))
        let at89 = await state(after: 89)
        XCTAssertEqual(at89, .toolRunning)
        _ = await state(after: 2)
        let at91 = await state(after: 0.4)
        XCTAssertEqual(at91, .idle)
    }

    func testDuplicateAndOutOfOrderEventsIgnored() async {
        await send(.promptSubmit, seq: 100)
        await send(.stop, seq: 200, key: "stop-1")
        let done = await state()
        XCTAssertEqual(done, .done)
        await send(.stop, seq: 200, key: "stop-1")
        await send(.toolStart(ToolInfo(name: "Bash", toolUseID: "late")), seq: 150)
        let stillDone = await state(after: 0.5)
        XCTAssertEqual(stillDone, .done)
    }

    func testClosedToolIsNotReopened() async {
        await send(.promptSubmit)
        await send(.toolStart(ToolInfo(name: "Bash", toolUseID: "t1")))
        await send(.toolEnd(toolUseID: "t1"))
        await send(.toolStart(ToolInfo(name: "Bash", toolUseID: "t1")))
        let result = await state(after: 1)
        XCTAssertEqual(result, .thinking)
    }

    func testMultiSessionPriority() async {
        await send(.promptSubmit, session: "a")
        await send(.toolStart(ToolInfo(name: "Read", toolUseID: "r1")), session: "b")
        let tool = await state()
        XCTAssertEqual(tool, .toolRunning)
        await send(.askUser("选哪个？"), session: "a")
        let input = await state()
        XCTAssertEqual(input, .waitingInput)
        let primary = await store.current.primary
        XCTAssertEqual(primary?.project, "a")
    }

    func testDoneAutoReturnsToIdleAndSessionEndGoesOffline() async {
        await send(.promptSubmit)
        await send(.stop)
        let done = await state()
        XCTAssertEqual(done, .done)
        _ = await state(after: 3)
        let idle = await state(after: 0.4)
        XCTAssertEqual(idle, .idle)
        await send(.sessionEnd)
        let offline = await state(after: 0.5)
        XCTAssertEqual(offline, .offline)
        _ = await state(after: 6)
        let sessions = await store.current.sessions
        XCTAssertTrue(sessions.isEmpty)
    }

    func testLongIdleSessionIsReclaimedAndNextEventStartsFreshMachine() async throws {
        var rules = StateRules()
        rules.idleRemoveAfter = 10
        let clock = FakeClock()
        let store = StateStore(rules: rules, now: { clock.now })
        await store.ingest(PetEvent(sessionID: "s1", kind: .sessionStart, cwd: "/tmp/old"))
        let originalSnapshot = await store.current
        let original = try XCTUnwrap(originalSnapshot.sessions.first)

        clock.advance(11)
        await store.tick()
        let expiredSnapshot = await store.current
        XCTAssertTrue(expiredSnapshot.sessions.isEmpty)

        await store.ingest(PetEvent(sessionID: "s1", kind: .sessionStart, cwd: "/tmp/new"))
        let restartedSnapshot = await store.current
        let restarted = try XCTUnwrap(restartedSnapshot.sessions.first)
        XCTAssertGreaterThan(restarted.startedAt, original.startedAt)
        XCTAssertEqual(restarted.cwd, "/tmp/new")
        XCTAssertEqual(restarted.recent.count, 1)
    }

    func testCachedPrimaryUpdatesWhenSessionDisplayChangesWithoutPriorityChange() async throws {
        await observeError("first failure")
        await store.ingest(PetEvent(sessionID: "s1", kind: .errorObserved(message: "updated failure", tool: nil),
                                    cwd: "/tmp/updated-project", dedupeKey: "second-error"))

        let snapshot = await store.current
        XCTAssertEqual(snapshot.sessions.first?.project, "updated-project")
        XCTAssertEqual(snapshot.primary?.project, "updated-project")
        XCTAssertEqual(snapshot.primary?.waitingText, "updated failure")
    }

    func testCachedPrimaryPreservesSessionOrderWhenStateTimesTie() async {
        await send(.sessionStart, session: "first")
        clock.advance(1)
        await send(.sessionStart, session: "second")
        clock.advance(1)
        await send(.promptSubmit, session: "second")
        // Both sessions become thinking at the same timestamp. The already
        // ordered session list must break the tie just as max(by:) did.
        await send(.promptSubmit, session: "first")

        let snapshot = await store.current
        XCTAssertEqual(snapshot.primary?.id, "first")
        XCTAssertEqual(snapshot.sessions.map(\.id), ["first", "second"])
    }

    func testIdleRetentionNeverReclaimsAnUnacknowledgedError() async throws {
        var rules = StateRules()
        rules.idleRemoveAfter = 1
        let clock = FakeClock()
        let store = StateStore(rules: rules, now: { clock.now })
        await store.ingest(PetEvent(sessionID: "s1", kind: .errorObserved(message: "保留失败提醒", tool: nil)))

        clock.advance(60)
        await store.tick()
        let retained = await store.current
        XCTAssertEqual(retained.sessions.count, 1)
        XCTAssertEqual(retained.primary?.pendingErrorMessage, "保留失败提醒")
        XCTAssertTrue(try XCTUnwrap(retained.primary?.hasPendingError))
    }

    func testUnacknowledgedErrorSurvivesAnotherSessionWorkingAndTimeouts() async {
        await observeError("构建失败", session: "error")
        let original = await store.current.primary

        for index in 0..<20 {
            clock.advance(10)
            await send(.toolStart(ToolInfo(name: "Read", toolUseID: "r\(index)")), session: "running")
            await store.tick()
            let snapshot = await store.current
            XCTAssertEqual(snapshot.state, .error)
            XCTAssertEqual(snapshot.primary?.id, "error")
            XCTAssertEqual(snapshot.primary?.waitingText, "构建失败")
            XCTAssertEqual(snapshot.primary?.errorID, original?.errorID)
            XCTAssertEqual(snapshot.primary?.stateSince, original?.stateSince)
        }
    }

    func testFailureEventUpdatesProjectPathForKnownSession() async throws {
        await store.ingest(PetEvent(sessionID: "codex:thread-1", kind: .sessionStart))
        await store.ingest(PetEvent(sessionID: "codex:thread-1",
                                    kind: .errorObserved(message: "模型请求失败", tool: nil),
                                    cwd: "/Users/demo/work/my-project"))

        let snapshot = await store.current
        XCTAssertEqual(snapshot.state, .error)
        XCTAssertEqual(try XCTUnwrap(snapshot.primary).cwd, "/Users/demo/work/my-project")
        XCTAssertEqual(snapshot.primary?.project, "my-project")
    }

    func testProjectUsesExplicitFallbackWhenPathIsMissing() {
        let withoutPath = SessionInfo(id: "codex:thread-1", cwd: nil, now: clock.now)
        let withEmptyPath = SessionInfo(id: "codex:thread-2", cwd: "", now: clock.now)

        XCTAssertEqual(withoutPath.project, "未记录项目")
        XCTAssertEqual(withEmptyPath.project, "未记录项目")
    }

    func testErrorKeepsOriginalDetailsWhileSameSessionContinues() async throws {
        let failedTool = ToolInfo(name: "Bash", summary: "swift build", toolUseID: "failed")
        let nextTool = ToolInfo(name: "Read", summary: "Package.swift", toolUseID: "next")
        await send(.toolStart(failedTool))
        await observeError("exit 1", tool: failedTool)
        await send(.promptSubmit)
        await send(.toolStart(nextTool))
        let before = await store.current
        XCTAssertEqual(before.state, .error)
        XCTAssertEqual(before.primary?.tool, failedTool)
        XCTAssertEqual(before.primary?.waitingText, "exit 1")

        try await acknowledgeDisplayedError()
        let after = await store.current
        XCTAssertEqual(after.state, .toolRunning)
        XCTAssertEqual(after.primary?.tool, nextTool)
        XCTAssertNil(after.primary?.waitingText)
        XCTAssertNil(after.primary?.errorID)
    }

    func testErrorSurvivesSameSessionCompletionAndRevealsIdleAfterAcknowledgement() async throws {
        await observeError("请求失败")
        await send(.promptSubmit)
        await send(.stop)
        let before = await state(after: 10)
        XCTAssertEqual(before, .error)

        try await acknowledgeDisplayedError()
        let after = await store.current
        XCTAssertEqual(after.state, .idle)
        XCTAssertNil(after.primary?.errorID)
    }

    func testAcknowledgementImmediatelyShowsOtherRunningSession() async throws {
        await send(.toolStart(ToolInfo(name: "Read", toolUseID: "r1")), session: "running")
        await observeError("请求失败", session: "error")

        // 不推进时钟：点击确认不应等待 error 的 minDwell 或降级防抖。
        try await acknowledgeDisplayedError()
        let after = await store.current
        XCTAssertEqual(after.state, .toolRunning)
        XCTAssertEqual(after.primary?.id, "running")
    }

    func testEndedSessionsKeepErrorsUntilAcknowledgement() async throws {
        await observeError("退出前发生错误")
        await send(.sessionEnd)
        let before = await state(after: 100)
        XCTAssertEqual(before, .error)
        let retained = await store.current.sessions
        XCTAssertEqual(retained.count, 1)

        try await acknowledgeDisplayedError()
        let after = await store.current
        XCTAssertEqual(after.state, .offline)
        XCTAssertTrue(after.sessions.isEmpty)
    }

    func testEndedSessionWithPendingErrorHasNoExpiredWakeDeadline() throws {
        let now = clock.now
        let rules = StateRules()
        var machine = SessionMachine(id: "s1", cwd: nil, now: now)
        _ = machine.apply(PetEvent(sessionID: "s1", kind: .errorObserved(message: "失败", tool: nil),
                                   dedupeKey: "test-error"), rules: rules, now: now)
        _ = machine.apply(PetEvent(sessionID: "s1", kind: .sessionEnd), rules: rules, now: now)
        let errorID = try XCTUnwrap(machine.displayInfo.errorID)
        clock.advance(100)
        _ = machine.tick(rules: rules, now: clock.now)

        XCTAssertNil(machine.removeAt)
        XCTAssertNil(machine.nextDeadline(rules: rules))
        XCTAssertTrue(machine.acknowledgeError(errorID: errorID))
        XCTAssertEqual(machine.removeAt, now.addingTimeInterval(rules.offlineRemoveAfter))
    }

    func testMultipleErrorsRequireIndividualAcknowledgements() async throws {
        await observeError("第一个错误", session: "first")
        clock.advance(1)
        await observeError("第二个错误", session: "second")
        let initial = await store.current
        XCTAssertEqual(initial.primary?.id, "second")

        try await acknowledgeDisplayedError()
        let remaining = await store.current
        XCTAssertEqual(remaining.state, .error)
        XCTAssertEqual(remaining.primary?.id, "first")
        XCTAssertEqual(remaining.primary?.waitingText, "第一个错误")

        try await acknowledgeDisplayedError()
        let cleared = await store.current
        XCTAssertEqual(cleared.state, .idle)
        XCTAssertTrue(cleared.sessions.allSatisfy { $0.errorID == nil })
    }

    func testOldAcknowledgementCannotClearNewError() async throws {
        await observeError("旧错误")
        let old = await store.current
        let oldID = try XCTUnwrap(old.primary?.errorID)
        await observeError("新错误")
        let new = await store.current
        XCTAssertNotEqual(new.primary?.errorID, oldID)

        await store.acknowledgeError(sessionID: "s1", errorID: oldID)
        let retained = await store.current
        XCTAssertEqual(retained.state, .error)
        XCTAssertEqual(retained.primary?.waitingText, "新错误")
        XCTAssertEqual(retained.primary?.errorID, new.primary?.errorID)
    }

    func testDuplicateObservedErrorsDoNotReappearButNewErrorsDo() async throws {
        await observeError("错误", key: "failure-1")
        let original = await store.current
        await observeError("重复错误", key: "failure-1")
        let duplicate = await store.current
        XCTAssertEqual(duplicate.primary?.errorID, original.primary?.errorID)
        try await acknowledgeDisplayedError()

        await observeError("重复错误", key: "failure-1")
        let ignored = await store.current
        XCTAssertEqual(ignored.state, .idle)
        XCTAssertNil(ignored.primary?.errorID)

        await observeError("新错误", key: "failure-2")
        let renewed = await store.current
        XCTAssertEqual(renewed.state, .error)
        XCTAssertNotNil(renewed.primary?.errorID)
        XCTAssertNotEqual(renewed.primary?.errorID, original.primary?.errorID)
    }

    func testWaitingKeepsPriorityWithoutDiscardingPendingError() async throws {
        await observeError("错误")
        let original = await store.current
        let originalErrorID = try XCTUnwrap(original.primary?.pendingErrorID)
        await send(.askUser("如何继续？"))
        let waiting = await store.current
        XCTAssertEqual(waiting.state, .waitingInput)
        XCTAssertEqual(waiting.primary?.waitingText, "如何继续？")
        XCTAssertNil(waiting.primary?.errorID)
        XCTAssertTrue(try XCTUnwrap(waiting.primary?.hasPendingError))
        XCTAssertEqual(waiting.primary?.pendingErrorID, originalErrorID)
        XCTAssertEqual(waiting.primary?.pendingErrorMessage, "错误")

        await send(.promptSubmit)
        let returned = await store.current
        XCTAssertEqual(returned.state, .error)
        XCTAssertTrue(try XCTUnwrap(returned.primary?.hasPendingError))
        XCTAssertEqual(returned.primary?.errorID, original.primary?.errorID)
        XCTAssertEqual(returned.primary?.pendingErrorID, originalErrorID)
        try await acknowledgeDisplayedError()
        let after = await store.current
        XCTAssertEqual(after.state, .thinking)
    }

    func testAcknowledgingPendingErrorDuringApprovalRestoresWaitingDetails() async throws {
        let permission = ToolInfo(name: "Bash", summary: "ls", toolUseID: "tool-1")
        await send(.toolStart(permission))
        await send(.permissionRequest(permission))
        await observeError("stream disconnected before completion")

        let approval = await store.current
        XCTAssertEqual(approval.state, .waitingApproval)
        XCTAssertNil(approval.primary?.errorID)
        XCTAssertEqual(approval.primary?.waitingText, "Bash ls")
        XCTAssertTrue(try XCTUnwrap(approval.primary?.hasPendingError))
        let pendingErrorID = try XCTUnwrap(approval.primary?.pendingErrorID)
        XCTAssertEqual(approval.primary?.pendingErrorMessage, "stream disconnected before completion")

        await store.acknowledgeError(sessionID: "s1", errorID: pendingErrorID)
        let acknowledged = await store.current
        XCTAssertEqual(acknowledged.state, .waitingApproval)
        XCTAssertNil(acknowledged.primary?.errorID)
        XCTAssertNil(acknowledged.primary?.pendingErrorID)
        XCTAssertNil(acknowledged.primary?.pendingErrorMessage)
        XCTAssertFalse(try XCTUnwrap(acknowledged.primary?.hasPendingError))
        XCTAssertEqual(acknowledged.primary?.waitingText, "Bash ls")
    }

    func testInterruptDoesNotAcknowledgeAnExistingError() async throws {
        await observeError("错误")
        await send(.promptSubmit)
        await send(.interrupt)
        let retained = await store.current
        XCTAssertEqual(retained.state, .error)

        try await acknowledgeDisplayedError()
        let after = await store.current
        XCTAssertEqual(after.state, .idle)
        XCTAssertNil(after.primary?.errorID)
    }
}
