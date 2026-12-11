import Foundation
import SQLite3
import XCTest
@testable import PetCore

final class CodexErrorMonitorTests: XCTestCase {
    private var root: URL!
    private var monitors: [CodexErrorMonitor] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("petx-codex-monitor-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for monitor in monitors { await monitor.stop() }
        monitors.removeAll()
        try FileManager.default.removeItem(at: root)
    }

    func testBaselineSkipsHistoryAndNewAPIFailureProducesAnEvent() async throws {
        let fixture = try Fixture(root: root)
        try fixture.thread("main")
        try fixture.turn("old", thread: "main", status: "failed")
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        XCTAssertTrue(recorder.events.isEmpty)

        let error = "{\"message\":\"  API connection failed  \",\"codexErrorInfo\":{\"httpConnectionFailed\":{\"httpStatusCode\":503}}}"
        try fixture.turn("new", thread: "main", status: "failed", error: error)
        await monitor.scanOnce()
        let event = try XCTUnwrap(recorder.events.first)
        XCTAssertEqual(recorder.events.count, 1)
        XCTAssertEqual(event.sessionID, "codex:main")
        XCTAssertEqual(event.seq, 0)
        XCTAssertEqual(event.cwd, "/tmp/project")
        XCTAssertEqual(event.kind, .errorObserved(message: "API connection failed", tool: nil))
        XCTAssertNotNil(event.dedupeKey)

        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 1, "Repeated scans must not recreate an acknowledged error")
        XCTAssertTrue(recorder.issues.isEmpty)
    }

    func testInProgressRowUpdatedInPlaceIsDetectedAndOtherTerminalStatusesAreIgnored() async throws {
        let fixture = try Fixture(root: root)
        try fixture.thread("main")
        try fixture.turn("running", thread: "main", status: "inProgress")
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        try fixture.turn("completed", thread: "main", status: "completed")
        try fixture.turn("interrupted", thread: "main", status: "interrupted")
        await monitor.scanOnce()
        XCTAssertTrue(recorder.events.isEmpty)
        try fixture.turn("running", thread: "main", status: "failed")
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 1)
        XCTAssertEqual(recorder.events.first?.sessionID, "codex:main")
    }

    func testSubagentsAndAttachedThreadsAreExcludedWhileCustomMainSourcesAreAccepted() async throws {
        let fixture = try Fixture(root: root)
        try fixture.thread("child", source: "{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"main\"}}}")
        try fixture.thread("attached", attachedParent: "main")
        try fixture.thread("empty-parent", attachedParent: "")
        try fixture.thread("custom", source: "{\"custom\":\"atlas\"}")
        try fixture.thread("cli", source: "cli")
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        for thread in ["child", "attached", "empty-parent", "custom", "cli"] {
            try fixture.turn("failure", thread: thread, status: "failed")
        }
        await monitor.scanOnce()
        XCTAssertEqual(Set(recorder.events.map(\.sessionID)), ["codex:custom", "codex:cli", "codex:empty-parent"])
        XCTAssertEqual(recorder.events.count, 3)
    }

    func testSimultaneousFailuresUseStableThreadAndTurnIdentity() async throws {
        let fixture = try Fixture(root: root)
        try fixture.thread("one")
        try fixture.thread("two")
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        try fixture.turn("same-turn", thread: "one", status: "failed")
        try fixture.turn("same-turn", thread: "two", status: "failed")
        try fixture.turn("another-turn", thread: "two", status: "failed")
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 3)
        XCTAssertEqual(Set(recorder.events.compactMap(\.dedupeKey)).count, 3)
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 3)
    }

    func testFailureWithoutMetadataWaitsForMetadataAndMalformedErrorStillNotifies() async throws {
        let fixture = try Fixture(root: root)
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        try fixture.turn("failure", thread: "late", status: "failed", error: "invalid-json")
        await monitor.scanOnce()
        XCTAssertTrue(recorder.events.isEmpty)
        try fixture.thread("late", cwd: "/tmp/late-project")
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 1)
        XCTAssertEqual(recorder.events.first?.cwd, "/tmp/late-project")
        XCTAssertEqual(recorder.events.first?.kind, .errorObserved(message: nil, tool: nil))
    }

    func testMissingFilesAreNotCreatedAndFirstReadableScanEstablishesBaseline() async throws {
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        XCTAssertEqual(recorder.issues.count, 1)
        XCTAssertNotNil(recorder.issues.first!)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("thread_history_1.sqlite").path))
        await monitor.scanOnce()
        XCTAssertEqual(recorder.issues.count, 1, "An unchanged issue should not be reported every second")

        let fixture = try Fixture(root: root)
        try fixture.thread("main")
        try fixture.turn("history", thread: "main", status: "failed")
        await monitor.scanOnce()
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertEqual(recorder.issues.count, 2)
        XCTAssertNil(recorder.issues.last!)
        try fixture.turn("new", thread: "main", status: "failed")
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 1)
    }

    func testBusyDatabaseRetriesWithoutLosingANewFailureAndReportsRecovery() async throws {
        let fixture = try Fixture(root: root)
        try fixture.thread("main")
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        try fixture.turn("new", thread: "main", status: "failed")
        try fixture.lockHistory()
        await monitor.scanOnce()
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertEqual(recorder.issues.count, 1)
        XCTAssertNotNil(recorder.issues.first!)
        try fixture.unlockHistory()
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 1)
        XCTAssertEqual(recorder.issues.count, 2)
        XCTAssertNil(recorder.issues.last!)
    }

    func testMissingStateDatabaseDoesNotCommitBaselineUntilBothDatabasesAreReady() async throws {
        let fixture = try Fixture(root: root, includeState: false)
        try fixture.turn("existing", thread: "main", status: "failed")
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        XCTAssertEqual(recorder.issues.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("state_5.sqlite").path))

        try fixture.createState()
        try fixture.thread("main")
        await monitor.scanOnce()
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertNil(recorder.issues.last!)
        try fixture.turn("new", thread: "main", status: "failed")
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 1)
    }

    func testPaginatedHistoryIsReadOnlyAndNeedsNoRolloutFile() async throws {
        let fixture = try Fixture(root: root)
        try fixture.thread("main")
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        try fixture.turn("new", thread: "main", status: "failed")
        let historyURL = root.appendingPathComponent("thread_history_1.sqlite")
        let stateURL = root.appendingPathComponent("state_5.sqlite")
        let historyBefore = try Data(contentsOf: historyURL)
        let stateBefore = try Data(contentsOf: stateURL)
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 1)
        XCTAssertEqual(try Data(contentsOf: historyURL), historyBefore)
        XCTAssertEqual(try Data(contentsOf: stateURL), stateBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("sessions").path))
    }

    func testStopDisablesScanningAndRestartDoesNotReplayDisabledFailures() async throws {
        let fixture = try Fixture(root: root)
        try fixture.thread("main")
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        try fixture.turn("first", thread: "main", status: "failed")
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 1)
        await monitor.stop()
        try fixture.turn("disabled", thread: "main", status: "failed")
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 1)
        await monitor.start()
        XCTAssertEqual(recorder.events.count, 1)
        try fixture.turn("after-restart", thread: "main", status: "failed")
        await monitor.scanOnce()
        XCTAssertEqual(recorder.events.count, 2)
    }

    func testTimerPollsAfterStartAndCancellationStopsFurtherEvents() async throws {
        let fixture = try Fixture(root: root)
        try fixture.thread("main")
        let (monitor, recorder) = makeMonitor()
        await monitor.start()
        try fixture.turn("timer", thread: "main", status: "failed")
        try await Task.sleep(nanoseconds: 1_250_000_000)
        XCTAssertEqual(recorder.events.count, 1)
        await monitor.stop()
        try fixture.turn("stopped", thread: "main", status: "failed")
        try await Task.sleep(nanoseconds: 1_250_000_000)
        XCTAssertEqual(recorder.events.count, 1)
    }

    private func makeMonitor() -> (CodexErrorMonitor, Recorder) {
        let recorder = Recorder()
        let monitor = CodexErrorMonitor(codexHome: root,
                                        onEvent: { recorder.record($0) },
                                        onIssue: { recorder.recordIssue($0) })
        monitors.append(monitor)
        return (monitor, recorder)
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [PetEvent] = []
    private var storedIssues: [String?] = []

    var events: [PetEvent] { lock.withLock { storedEvents } }
    var issues: [String?] { lock.withLock { storedIssues } }

    func record(_ event: PetEvent) { lock.withLock { storedEvents.append(event) } }
    func recordIssue(_ issue: String?) { lock.withLock { storedIssues.append(issue) } }
}

private final class Fixture {
    private let history: OpaquePointer
    private var state: OpaquePointer?
    private let stateURL: URL

    init(root: URL, includeState: Bool = true) throws {
        stateURL = root.appendingPathComponent("state_5.sqlite")
        history = try Self.open(root.appendingPathComponent("thread_history_1.sqlite"))
        try execute(history, sql: """
            CREATE TABLE thread_turns (
                thread_id TEXT NOT NULL, turn_id TEXT NOT NULL, status TEXT NOT NULL,
                error_json TEXT, completed_at INTEGER, PRIMARY KEY(thread_id, turn_id)
            )
            """)
        if includeState { try createState() }
    }

    func createState() throws {
        let opened = try Self.open(stateURL)
        state = opened
        try execute(opened, sql: """
            CREATE TABLE threads (
                id TEXT PRIMARY KEY, source TEXT NOT NULL, cwd TEXT NOT NULL,
                attached_thread_parent_id TEXT, history_mode TEXT NOT NULL DEFAULT 'paginated'
            )
            """)
    }

    deinit {
        sqlite3_close_v2(history)
        sqlite3_close_v2(state)
    }

    func thread(_ id: String, source: String = "vscode", cwd: String = "/tmp/project",
                attachedParent: String? = nil) throws {
        guard let state else { throw NSError(domain: "Fixture missing state", code: 0) }
        try execute(state, sql: "INSERT INTO threads (id, source, cwd, attached_thread_parent_id) VALUES (?1, ?2, ?3, ?4)",
                    values: [id, source, cwd, attachedParent])
    }

    func turn(_ id: String, thread: String, status: String,
              error: String? = "{\"message\":\"Turn failed\"}") throws {
        try execute(history, sql: """
            INSERT INTO thread_turns VALUES (?1, ?2, ?3, ?4, 1796816316)
            ON CONFLICT(thread_id, turn_id) DO UPDATE SET status = excluded.status,
            error_json = excluded.error_json, completed_at = excluded.completed_at
            """, values: [thread, id, status, error])
    }

    func lockHistory() throws { try execute(history, sql: "BEGIN EXCLUSIVE") }
    func unlockHistory() throws { try execute(history, sql: "COMMIT") }

    private static func open(_ url: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let result = sqlite3_open(url.path, &handle)
        guard result == SQLITE_OK, let handle else {
            throw NSError(domain: "Fixture", code: Int(result))
        }
        return handle
    }

    private func execute(_ database: OpaquePointer, sql: String, values: [String?] = []) throws {
        var prepared: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &prepared, nil)
        guard result == SQLITE_OK, let prepared else {
            throw NSError(domain: "Fixture prepare", code: Int(result))
        }
        defer { sqlite3_finalize(prepared) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let bound: Int32
            if let value { bound = sqlite3_bind_text(prepared, Int32(index + 1), value, -1, transient) }
            else { bound = sqlite3_bind_null(prepared, Int32(index + 1)) }
            guard bound == SQLITE_OK else { throw NSError(domain: "Fixture bind", code: Int(bound)) }
        }
        let step = sqlite3_step(prepared)
        guard step == SQLITE_DONE else { throw NSError(domain: "Fixture step", code: Int(step)) }
    }
}
