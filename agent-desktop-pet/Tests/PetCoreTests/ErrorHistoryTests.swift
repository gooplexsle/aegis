import Foundation
import XCTest
@testable import PetCore

final class ErrorHistoryTests: XCTestCase {
    func testMainAndSubagentErrorsKeepIdentityAndHistoryAcrossRetryAndAcknowledgement() async throws {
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
        let firstModelFailure = await store.current.errorRecords[0]
        XCTAssertEqual(firstModelFailure.source, .mainAgent)

        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .modelRequestStart(requestID: "request-1", attempt: 2),
                                    cwd: "/work/project"))
        records = await store.current.errorRecords
        XCTAssertEqual(records.count, 2, "The first attempt remains in persistent history after a retry")
        var snapshot = await store.current
        XCTAssertTrue(snapshot.sessions.first?.hasPendingError ?? false,
                      "The unread failure remains visible while Codex retries")

        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .modelRequestResult(requestID: "request-1", attempt: 2,
                                                              status: "failed", error: "retry failed"),
                                    cwd: "/work/project", dedupeKey: "request-1:2"))
        await store.ingest(PetEvent(sessionID: sessionID,
                                    kind: .subagentStop(agentID: "agent-7", agentType: "reviewer",
                                                        failure: "subagent failed"),
                                    cwd: "/work/project", dedupeKey: "subagent:agent-7"))

        snapshot = await store.current
        XCTAssertEqual(snapshot.errorRecords.count, 4)
        let subagent = try XCTUnwrap(snapshot.errorRecords.first)
        XCTAssertEqual(subagent.source, .subagent)
        XCTAssertEqual(subagent.agentID, "agent-7")
        XCTAssertEqual(subagent.agentType, "reviewer")
        XCTAssertEqual(subagent.agentLabel, "子代理·reviewer")
        let pendingID = try XCTUnwrap(snapshot.sessions.first?.pendingErrorID)
        await store.acknowledgeError(sessionID: sessionID, errorID: pendingID)
        snapshot = await store.current
        XCTAssertFalse(snapshot.sessions.first?.hasPendingError ?? true)
        XCTAssertEqual(snapshot.errorRecords.count, 4, "Acknowledgement is not deletion")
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

    func testDeletingOlderHistoryRecordDoesNotAcknowledgeNewPendingFailure() async throws {
        let store = StateStore()
        let sessionID = "session-1"
        await store.ingest(modelFailure(sessionID: sessionID, requestID: "old", key: "old"))
        await store.ingest(modelFailure(sessionID: sessionID, requestID: "new", key: "new"))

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
        await previous.ingest(modelFailure(sessionID: "archived", requestID: "past", key: "past"))

        let store = StateStore(errorHistoryURL: url)
        await store.ingest(PetEvent(sessionID: "first", kind: .promptSubmit))
        await store.ingest(modelFailure(sessionID: "first", requestID: "failed", key: "failed"))
        let subagentFailure = PetEvent(sessionID: "second",
                                       kind: .subagentStop(agentID: "agent", agentType: "reviewer", failure: "error"),
                                       dedupeKey: "subagent-failed")
        await store.ingest(subagentFailure)
        let before = await store.current
        XCTAssertEqual(before.errorRecords.count, 3)
        XCTAssertEqual(before.sessions.filter(\.hasPendingError).count, 2)

        await store.deleteErrorRecords(ids: Set(before.errorRecords.map(\.id)))
        let cleared = await store.current
        XCTAssertTrue(cleared.errorRecords.isEmpty)
        XCTAssertFalse(cleared.sessions.contains(where: \.hasPendingError))
        XCTAssertEqual(cleared.sessions.first(where: { $0.id == "first" })?.state, .thinking)

        await store.ingest(subagentFailure)
        let replayed = await store.current
        XCTAssertTrue(replayed.errorRecords.isEmpty, "Clearing history must preserve event deduplication")
        let reopened = await StateStore(errorHistoryURL: url).current
        XCTAssertNil(reopened.notice)
        XCTAssertTrue(reopened.errorRecords.isEmpty)
    }

    func testClearHistoryPreservesNewFailureInSameSessionAfterClick() async throws {
        let url = temporaryHistoryURL()
        let store = StateStore(errorHistoryURL: url)
        await store.ingest(modelFailure(sessionID: "first", requestID: "old", key: "old"))
        await store.ingest(modelFailure(sessionID: "second", requestID: "other", key: "other"))
        let atClick = await store.current

        await store.ingest(modelFailure(sessionID: "first", requestID: "new", key: "new"))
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

    private func modelFailure(sessionID: String, requestID: String, key: String) -> PetEvent {
        PetEvent(sessionID: sessionID,
                 kind: .modelRequestResult(requestID: requestID, attempt: 1,
                                           status: "failed", error: "failure \(requestID)"),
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
