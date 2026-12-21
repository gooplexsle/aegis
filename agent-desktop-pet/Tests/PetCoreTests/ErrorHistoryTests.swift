import Foundation
import XCTest
@testable import PetCore

final class ErrorHistoryTests: XCTestCase {
    func testEachAcceptedTurnIsRecordedOnceAndSurvivesRestart() async throws {
        let paths = PetPaths(root: temporaryHistoryURL().deletingLastPathComponent())
        let clock = FakeClock()
        let store = StateStore(now: { clock.now }, completionHistoryURL: paths.completionHistory)
        let first = PetEvent(sessionID: "codex:project", seq: 10, kind: .stop,
                             cwd: "/work/first", dedupeKey: "Stop:turn1")
        await store.ingest(first)
        await store.ingest(first)
        await store.ingest(PetEvent(sessionID: first.sessionID, seq: 11, kind: .stop,
                                    cwd: "/work/second", dedupeKey: "Stop:turn2"))
        clock.advance(1)
        await store.ingest(PetEvent(sessionID: first.sessionID, seq: 9, kind: .stop, dedupeKey: "Stop:old"))

        let snapshot = await store.current
        XCTAssertEqual(snapshot.completionRecords.map(\.project), ["second", "first"])
        XCTAssertEqual(Set(snapshot.completionRecords.map(\.id)).count, 2)
        XCTAssertEqual(Set(snapshot.completionRecords.map(\.completedAt)).count, 2)
        XCTAssertEqual(snapshot.completionRecords.first?.completedAt, snapshot.primary?.lastCompletedTurnAt)
        XCTAssertEqual(snapshot.completionRecords.first?.sessionID, first.sessionID)
        XCTAssertTrue(snapshot.errorRecords.isEmpty)

        let restored = await StateStore(completionHistoryURL: paths.completionHistory).current
        XCTAssertEqual(restored.completionRecords, snapshot.completionRecords)
        XCTAssertTrue(restored.sessions.isEmpty)
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.completionHistory.path)
        let mode = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)
    }

    func testFinalModelFailureDoesNotRepeatAnEarlierCompletion() async {
        let store = StateStore()
        let sessionID = "codex:project"
        await store.ingest(PetEvent(sessionID: sessionID, kind: .stop, dedupeKey: "Stop:completed"))
        let original = await store.current.completionRecords
        XCTAssertEqual(original.count, 1)
        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .modelRequestResult(requestID: "failed-request", attempt: 1,
                                                              status: "failed", error: "timeout")))
        await store.ingest(PetEvent(sessionID: sessionID, kind: .stop, dedupeKey: "Stop:failed"))
        let failed = await store.current
        XCTAssertEqual(failed.completionRecords, original)
        XCTAssertEqual(failed.errorRecords.count, 1)
    }

    func testMixedDeletionOnlyRemovesMessagesPresentAtClick() async throws {
        let paths = PetPaths(root: temporaryHistoryURL().deletingLastPathComponent())
        let store = StateStore(errorHistoryURL: paths.errorHistory, completionHistoryURL: paths.completionHistory)
        let sessionID = "codex:project"
        await store.ingest(errorEvent(sessionID: sessionID, messageID: "old", key: "error:old"))
        await store.ingest(PetEvent(sessionID: sessionID, kind: .stop, dedupeKey: "Stop:old"))
        let atClick = await store.current
        XCTAssertEqual(atClick.errorRecords.count, 1)
        XCTAssertEqual(atClick.completionRecords.count, 1)

        let newStop = PetEvent(sessionID: sessionID, kind: .stop, dedupeKey: "Stop:new")
        await store.ingest(newStop)
        await store.ingest(errorEvent(sessionID: sessionID, messageID: "new", key: "error:new"))
        let beforeDelete = await store.current
        let newerError = try XCTUnwrap(beforeDelete.errorRecords.first)
        let newerCompletion = try XCTUnwrap(beforeDelete.completionRecords.first)
        await store.deleteMessages(errorIDs: Set(atClick.errorRecords.map(\.id)),
                                   completionIDs: Set(atClick.completionRecords.map(\.id)))
        let remaining = await store.current
        XCTAssertEqual(remaining.completionRecords, [newerCompletion])
        XCTAssertEqual(remaining.errorRecords, [newerError])
        XCTAssertEqual(remaining.primary?.pendingErrorID, newerError.id)

        await store.deleteMessages(errorIDs: [newerError.id], completionIDs: [newerCompletion.id])
        await store.tick()
        await store.ingest(newStop)
        await store.setNotice("refresh")
        let cleared = await store.current
        XCTAssertTrue(cleared.errorRecords.isEmpty)
        XCTAssertTrue(cleared.completionRecords.isEmpty)
        XCTAssertNil(cleared.primary?.pendingErrorID)
        let reopened = await StateStore(errorHistoryURL: paths.errorHistory,
                                        completionHistoryURL: paths.completionHistory).current
        XCTAssertTrue(reopened.completionRecords.isEmpty)
        XCTAssertTrue(reopened.errorRecords.isEmpty)
    }

    func testDamagedCompletionHistoryIsProtectedWhileErrorsStillPersist() async throws {
        let paths = PetPaths(root: temporaryHistoryURL().deletingLastPathComponent())
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        let original = Data("damaged".utf8)
        try original.write(to: paths.completionHistory)
        let store = StateStore(errorHistoryURL: paths.errorHistory, completionHistoryURL: paths.completionHistory)
        await store.ingest(PetEvent(sessionID: "completed", kind: .stop))
        await store.ingest(errorEvent(sessionID: "failed", messageID: "failed", key: "failure"))
        let snapshot = await store.current
        XCTAssertEqual(snapshot.completionRecords.count, 1)
        XCTAssertTrue(snapshot.notice?.contains("完成记录读取失败") == true)
        XCTAssertEqual(try Data(contentsOf: paths.completionHistory), original)
        let reopened = await StateStore(errorHistoryURL: paths.errorHistory).current
        XCTAssertEqual(reopened.errorRecords, snapshot.errorRecords)
    }

    func testMainErrorsKeepIdentityAndHistoryWhileSubagentFailuresAreIgnored() async throws {
        let url = temporaryHistoryURL()
        let store = StateStore(errorHistoryURL: url)
        let sessionID = "codex:thread-main"

        await store.ingest(PetEvent(sessionID: sessionID, kind: .errorObserved(message: "main failure", tool: nil),
                                    cwd: "/work/project"))
        var records = await store.current.errorRecords
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].source, .mainAgent)
        XCTAssertEqual(records[0].agentLabel, "主代理")
        XCTAssertEqual(records[0].project, "project")
        XCTAssertEqual(records[0].message, "main failure")

        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .modelRequestResult(requestID: "request-1", attempt: 1,
                                                              status: "failed", error: "request failed"),
                                    cwd: "/work/project", dedupeKey: "request-1:1"))
        var snapshot = await store.current
        XCTAssertEqual(snapshot.errorRecords.count, 1, "A request failure remains provisional until the turn ends")
        XCTAssertTrue(snapshot.sessions.first?.pendingErrorMessage?.contains("main failure") == true)

        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .modelRequestStart(requestID: "request-1", attempt: 2),
                                    cwd: "/work/project"))
        records = await store.current.errorRecords
        XCTAssertEqual(records.count, 1, "Retries do not write provisional failures to history")
        snapshot = await store.current
        XCTAssertTrue(snapshot.sessions.first?.hasPendingError ?? false,
                      "An explicit error remains visible while Codex retries")
        XCTAssertTrue(snapshot.sessions.first?.pendingErrorMessage?.contains("main failure") == true)

        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .modelRequestResult(requestID: "request-1", attempt: 2,
                                                              status: "failed", error: "retry failed"),
                                    cwd: "/work/project", dedupeKey: "request-1:2"))
        let beforeStop = await store.current
        XCTAssertEqual(beforeStop.errorRecords.count, 1)
        XCTAssertTrue(beforeStop.primary?.pendingErrorMessage?.contains("main failure") == true)
        await store.ingest(PetEvent(sessionID: sessionID, kind: .stop, cwd: "/work/project",
                                    dedupeKey: "request-1:stop"))
        let finalized = await store.current
        XCTAssertEqual(finalized.errorRecords.count, 2)
        XCTAssertTrue(finalized.errorRecords.first?.message.contains("retry failed") == true)
        XCTAssertTrue(finalized.primary?.pendingErrorMessage?.contains("retry failed") == true)

        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .subagentStop(agentID: "agent-7", agentType: "reviewer",
                                                        failure: "subagent failed"),
                                    cwd: "/work/project", dedupeKey: "subagent:agent-7"))

        snapshot = await store.current
        XCTAssertEqual(snapshot.errorRecords.count, 2)
        XCTAssertEqual(snapshot.errorRecords, finalized.errorRecords)
        XCTAssertEqual(snapshot.primary?.pendingErrorID, finalized.primary?.pendingErrorID)
        XCTAssertTrue(snapshot.errorRecords.allSatisfy { $0.source == .mainAgent })
        let pendingID = try XCTUnwrap(snapshot.sessions.first?.pendingErrorID)
        await store.acknowledgeError(sessionID: sessionID, errorID: pendingID)
        snapshot = await store.current
        XCTAssertFalse(snapshot.sessions.first?.hasPendingError ?? true)
        XCTAssertEqual(snapshot.errorRecords.count, 2, "Acknowledgement is not deletion")
    }

    func testDuplicateEventAddsOneHistoryRecord() async {
        let store = StateStore()
        let event = PetEvent(sessionID: "session-1", kind: .errorObserved(message: "failure", tool: nil),
                             cwd: "/work/duplicate", dedupeKey: "same-error")
        await store.ingest(event)
        await store.ingest(event)

        let snapshot = await store.current
        XCTAssertEqual(snapshot.errorRecords.count, 1)
    }

    func testDecodedSubagentModelRequestResultsDoNotCreateSessionsOrHistory() async {
        let store = StateStore()
        let decoder = PetEventDecoder()
        let failedPayload = #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"parent-session","thread_id":"child-thread","request_id":"child-failed","attempt_number":1,"status":"failed","error":"provider timeout","agent_id":"agent-9","agent_type":"reviewer","cwd":"/work/parent-project"}"#
        let failure = HookRequest(headers: ["x-pet-agent": "codex"], body: Data(failedPayload.utf8),
                                  receivedAt: Date())
        for event in decoder.decode(failure) { await store.ingest(event) }

        for status in ["completed", "cancelled"] {
            let payload = #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"parent-session","thread_id":"child-thread","request_id":"child-\#(status)","attempt_number":1,"status":"\#(status)","agent_id":"agent-9","agent_type":"reviewer","cwd":"/work/parent-project"}"#
            let request = HookRequest(headers: ["x-pet-agent": "codex"], body: Data(payload.utf8),
                                      receivedAt: Date())
            for event in decoder.decode(request) { await store.ingest(event) }
        }

        let snapshot = await store.current
        XCTAssertTrue(snapshot.errorRecords.isEmpty)
        XCTAssertTrue(snapshot.sessions.isEmpty)
    }

    func testIgnoredSubagentRequestDoesNotReplaceKnownParentProject() async {
        let store = StateStore()
        await store.ingest(PetEvent(sessionID: "codex:parent-session",
                                    kind: .modelRequestStart(requestID: "parent-request", attempt: 1),
                                    cwd: "/work/parent-project"))
        let payload = #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"parent-session","thread_id":"child-thread","request_id":"child-failed","attempt_number":1,"status":"failed","error":"provider timeout","agent_id":"agent-9","agent_type":"reviewer","cwd":"/work/child-worktree"}"#
        let hook = HookRequest(headers: ["x-pet-agent": "codex"], body: Data(payload.utf8), receivedAt: Date())
        for event in PetEventDecoder().decode(hook) { await store.ingest(event) }

        let snapshot = await store.current
        XCTAssertEqual(snapshot.primary?.cwd, "/work/parent-project")
        XCTAssertTrue(snapshot.errorRecords.isEmpty)
        XCTAssertFalse(snapshot.primary?.hasPendingError ?? true)
    }

    func testIgnoringNewSubagentFailuresPreservesExistingHistoryFile() async throws {
        let url = temporaryHistoryURL()
        let archived = PetErrorRecord(id: UUID(), sessionID: "legacy-parent", project: "legacy-project",
                                      source: .subagent, agentID: "old-agent", agentType: "worker",
                                      message: "previously recorded child failure", occurredAt: Date())
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = try JSONEncoder().encode([archived])
        try original.write(to: url)
        let store = StateStore(errorHistoryURL: url)

        await store.ingest(PetEvent(sessionID: "new-parent",
                                    kind: .errorObserved(message: "ignored child failure",
                                                         tool: ToolInfo(name: "Subagent", toolUseID: "new-agent"))))
        await store.ingest(PetEvent(sessionID: "new-parent",
                                    kind: .subagentStop(agentID: "new-agent", agentType: "worker",
                                                        failure: "ignored stop failure")))

        let snapshot = await store.current
        XCTAssertEqual(snapshot.errorRecords, [archived])
        XCTAssertFalse(snapshot.sessions.contains(where: \.hasPendingError))
        XCTAssertEqual(try Data(contentsOf: url), original, "Ignoring new child failures must not rewrite older history")
    }

    func testDeletingOlderHistoryRecordDoesNotAcknowledgeNewPendingFailure() async throws {
        let store = StateStore()
        let sessionID = "session-1"
        await store.ingest(errorEvent(sessionID: sessionID, messageID: "old", key: "old"))
        await store.ingest(errorEvent(sessionID: sessionID, messageID: "new", key: "new"))

        let records = await store.current.errorRecords
        XCTAssertEqual(records.count, 2)
        let newer = try XCTUnwrap(records.first)
        let older = try XCTUnwrap(records.last)
        let currentPendingID = await store.current.sessions.first?.pendingErrorID
        XCTAssertEqual(currentPendingID, newer.id)

        await store.deleteErrorRecord(id: older.id)
        var snapshot = await store.current
        XCTAssertEqual(snapshot.errorRecords.map(\.id), [newer.id])
        XCTAssertEqual(snapshot.sessions.first?.pendingErrorID, newer.id)

        // An unknown/stale delete id is a no-op too.
        await store.deleteErrorRecord(id: UUID())
        snapshot = await store.current
        XCTAssertEqual(snapshot.sessions.first?.pendingErrorID, newer.id)
        XCTAssertEqual(snapshot.errorRecords.map(\.id), [newer.id])

        await store.deleteErrorRecord(id: newer.id)
        snapshot = await store.current
        XCTAssertTrue(snapshot.errorRecords.isEmpty)
        XCTAssertFalse(snapshot.sessions.first?.hasPendingError ?? true)
    }

    func testClearHistoryDismissesAllSessionsAndPersistsAcrossRestart() async {
        let url = temporaryHistoryURL()
        let previous = StateStore(errorHistoryURL: url)
        await previous.ingest(errorEvent(sessionID: "archived", messageID: "past", key: "past"))

        let store = StateStore(errorHistoryURL: url)
        await store.ingest(PetEvent(sessionID: "first", kind: .promptSubmit))
        await store.ingest(errorEvent(sessionID: "first", messageID: "failed", key: "failed"))
        let secondFailure = errorEvent(sessionID: "second", messageID: "second-failed", key: "second-failed")
        await store.ingest(secondFailure)
        let before = await store.current
        XCTAssertEqual(before.errorRecords.count, 3)
        XCTAssertEqual(before.sessions.filter(\.hasPendingError).count, 2)

        await store.deleteErrorRecords(ids: Set(before.errorRecords.map(\.id)))
        let cleared = await store.current
        XCTAssertTrue(cleared.errorRecords.isEmpty)
        XCTAssertFalse(cleared.sessions.contains(where: \.hasPendingError))
        XCTAssertEqual(cleared.sessions.first(where: { $0.id == "first" })?.state, .thinking)

        await store.ingest(secondFailure)
        let replayed = await store.current
        XCTAssertTrue(replayed.errorRecords.isEmpty, "Clearing history must preserve event deduplication")
        let reopened = await StateStore(errorHistoryURL: url).current
        XCTAssertNil(reopened.notice)
        XCTAssertTrue(reopened.errorRecords.isEmpty)
    }

    func testClearHistoryPreservesNewFailureInSameSessionAfterClick() async throws {
        let url = temporaryHistoryURL()
        let store = StateStore(errorHistoryURL: url)
        await store.ingest(errorEvent(sessionID: "first", messageID: "old", key: "old"))
        await store.ingest(errorEvent(sessionID: "second", messageID: "other", key: "other"))
        let atClick = await store.current

        await store.ingest(errorEvent(sessionID: "first", messageID: "new", key: "new"))
        let beforeClear = await store.current
        let newest = try XCTUnwrap(beforeClear.errorRecords.first)
        await store.deleteErrorRecords(ids: Set(atClick.errorRecords.map(\.id)))

        let remaining = await store.current
        XCTAssertEqual(remaining.errorRecords, [newest])
        XCTAssertEqual(remaining.sessions.compactMap(\.pendingErrorID), [newest.id])
        let reopened = await StateStore(errorHistoryURL: url).current
        XCTAssertEqual(reopened.errorRecords, [newest])
    }

    func testHistoryLoadsWithoutRestoringPendingErrorsAndPersistsDeletion() async throws {
        let url = temporaryHistoryURL()
        let first = StateStore(errorHistoryURL: url)
        await first.ingest(PetEvent(sessionID: "session-1", kind: .errorObserved(message: "persisted", tool: nil),
                                    cwd: "/work/persistent"))
        let firstSnapshot = await first.current
        let record = try XCTUnwrap(firstSnapshot.errorRecords.first)

        let reopened = StateStore(errorHistoryURL: url)
        var snapshot = await reopened.current
        XCTAssertEqual(snapshot.errorRecords, [record])
        XCTAssertTrue(snapshot.sessions.isEmpty, "History loading must not restore live pending errors")

        await reopened.deleteErrorRecord(id: record.id)
        let afterDelete = StateStore(errorHistoryURL: url)
        snapshot = await afterDelete.current
        XCTAssertTrue(snapshot.errorRecords.isEmpty)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)
        let fileMode = try XCTUnwrap(fileAttributes[.posixPermissions] as? NSNumber)
        let directoryMode = try XCTUnwrap(directoryAttributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(fileMode.intValue & 0o777, 0o600)
        XCTAssertEqual(directoryMode.intValue & 0o777, 0o700)
    }

    func testDamagedHistoryIsPreservedAndIssueSurvivesListenerNoticeClear() async throws {
        let url = temporaryHistoryURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let store = StateStore(errorHistoryURL: url)
        let originalBytes = try Data(contentsOf: url)

        await store.ingest(PetEvent(sessionID: "session-1", kind: .errorObserved(message: "in memory", tool: nil),
                                    cwd: "/work/damaged"))
        await store.setNotice("listener issue")
        let withListenerIssue = await store.current
        XCTAssertTrue(withListenerIssue.notice?.contains("listener issue") == true)
        await store.setNotice(nil)

        let snapshot = await store.current
        XCTAssertEqual(snapshot.errorRecords.count, 1)
        XCTAssertTrue(snapshot.notice?.contains("错误记录读取失败") == true)
        XCTAssertEqual(try Data(contentsOf: url), originalBytes)
    }

    func testSaveFailureKeepsRecordInMemoryAndAppearsInNotice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blockingFile = root.appendingPathComponent("parent-file")
        try Data("x".utf8).write(to: blockingFile)
        let url = blockingFile.appendingPathComponent("errors.json")
        let store = StateStore(errorHistoryURL: url)

        await store.ingest(PetEvent(sessionID: "session-1", kind: .errorObserved(message: "saved in memory", tool: nil)))
        await store.setNotice(nil)
        let snapshot = await store.current
        XCTAssertEqual(snapshot.errorRecords.count, 1)
        XCTAssertTrue(snapshot.notice?.contains("错误记录保存失败") == true)
    }

    func testMessagePreviewFlattensLinesAndTruncatesAt120Characters() {
        let record = PetErrorRecord(id: UUID(), sessionID: "session", project: "project", source: .mainAgent,
                                    message: String(repeating: "x", count: 119) + "\nextra", occurredAt: Date())
        XCTAssertEqual(record.messagePreview, String(repeating: "x", count: 119) + " …")

        let long = PetErrorRecord(id: UUID(), sessionID: "session", project: "project", source: .mainAgent,
                                  message: String(repeating: "y", count: 121), occurredAt: Date())
        XCTAssertEqual(long.messagePreview, String(repeating: "y", count: 120) + "…")
    }

    private func errorEvent(sessionID: String, messageID: String, key: String) -> PetEvent {
        PetEvent(sessionID: sessionID,
                 kind: .errorObserved(message: "failure \(messageID)", tool: nil),
                 cwd: "/work/project", dedupeKey: key)
    }

    private func temporaryHistoryURL() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PetErrorHistory-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent("errors.json")
    }
}
