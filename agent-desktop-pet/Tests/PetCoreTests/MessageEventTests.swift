import PetCore
import XCTest
@testable import PetCore

final class MessageEventTests: XCTestCase {
    func testRapidMixedMessagesRemainAvailableWhenSnapshotsAreCoalesced() async throws {
        let clock = FakeClock()
        let store = StateStore(now: { clock.now })
        var iterator = store.messageEvents.makeAsyncIterator()

        await store.ingest(PetEvent(sessionID: "codex:first", kind: .stop, cwd: "/work/first"))
        clock.advance(1)
        await store.ingest(PetEvent(sessionID: "codex:failed", kind: .errorObserved(message: "failed", tool: nil),
                                    cwd: "/work/failed"))
        clock.advance(1)
        await store.ingest(PetEvent(sessionID: "codex:second", kind: .stop, cwd: "/work/second"))

        let firstResult = await iterator.next()
        let secondResult = await iterator.next()
        let thirdResult = await iterator.next()
        let first = try XCTUnwrap(firstResult)
        let second = try XCTUnwrap(secondResult)
        let third = try XCTUnwrap(thirdResult)

        guard case .completion(let firstSession, let firstDate) = first else {
            return XCTFail("Expected the first completion")
        }
        XCTAssertEqual(firstSession.id, "codex:first")
        XCTAssertEqual(firstDate, Date(timeIntervalSince1970: 1_000_000))

        guard case .error(let failedSession, let failedID) = second else {
            return XCTFail("Expected the error message")
        }
        XCTAssertEqual(failedSession.id, "codex:failed")
        XCTAssertEqual(failedSession.pendingErrorID, failedID)
        XCTAssertEqual(failedSession.pendingErrorMessage, "failed")

        guard case .completion(let secondSession, let secondDate) = third else {
            return XCTFail("Expected the second completion")
        }
        XCTAssertEqual(secondSession.id, "codex:second")
        XCTAssertEqual(secondDate, Date(timeIntervalSince1970: 1_000_002))
        let snapshot = await store.current
        XCTAssertEqual(snapshot.completionRecords.count, 2)
    }

    func testRetryAttemptsStaySilentUntilStopFinalizesTheLastFailure() async throws {
        let store = StateStore()
        var iterator = store.messageEvents.makeAsyncIterator()
        let sessionID = "codex:retry"

        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .modelRequestResult(requestID: "request-1", attempt: 1,
                                                              status: "failed", error: "first retry")))
        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .modelRequestStart(requestID: "request-1", attempt: 2)))
        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .modelRequestResult(requestID: "request-1", attempt: 2,
                                                              status: "failed", error: "last retry")))
        let beforeStop = await store.current
        XCTAssertTrue(beforeStop.errorRecords.isEmpty)

        await store.ingest(PetEvent(sessionID: sessionID, kind: .stop))
        let eventResult = await iterator.next()
        let event = try XCTUnwrap(eventResult)
        guard case .error(let session, let errorID) = event else {
            return XCTFail("Expected a final error message")
        }
        XCTAssertEqual(session.pendingErrorID, errorID)
        XCTAssertTrue(session.pendingErrorMessage?.contains("last retry") == true)
        XCTAssertFalse(session.pendingErrorMessage?.contains("first retry") == true)
        let afterStop = await store.current
        XCTAssertEqual(afterStop.errorRecords.count, 1)
    }

    func testInactivityFinalizesRetryFailureAndSubagentFailuresStaySilent() async throws {
        let clock = FakeClock()
        var rules = StateRules()
        rules.inactivityTimeout = 1
        let store = StateStore(rules: rules, now: { clock.now })
        var iterator = store.messageEvents.makeAsyncIterator()

        await store.ingest(PetEvent(sessionID: "codex:child",
                                    kind: .errorObserved(message: "child failure",
                                                         tool: ToolInfo(name: "Subagent"))))
        await store.ingest(PetEvent(sessionID: "codex:retry",
                                    kind: .modelRequestResult(requestID: "request-1", attempt: 1,
                                                              status: "failed", error: "final by timeout")))
        clock.advance(1.1)
        await store.tick()

        let eventResult = await iterator.next()
        let event = try XCTUnwrap(eventResult)
        guard case .error(let session, _) = event else {
            return XCTFail("Expected the timed out retry to become a message")
        }
        XCTAssertEqual(session.id, "codex:retry")
        XCTAssertTrue(session.pendingErrorMessage?.contains("final by timeout") == true)
        let snapshot = await store.current
        XCTAssertEqual(snapshot.errorRecords.count, 1)
    }
}
