import Foundation
import SQLite3
import XCTest
@testable import PetCore

/// Exercises the real SQLite reader and asynchronous pipe together with the state store.
final class CodexErrorPipelineTests: XCTestCase {
    private var root: URL!
    private var monitors: [CodexErrorMonitor] = []
    private var pipes: [EventPipe] = []
    private var consumers: [Task<Void, Never>] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("petx-error-pipeline-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for monitor in monitors { await monitor.stop() }
        for pipe in pipes { pipe.finish() }
        for consumer in consumers {
            consumer.cancel()
            await consumer.value
        }
        monitors.removeAll()
        pipes.removeAll()
        consumers.removeAll()
        try FileManager.default.removeItem(at: root)
    }

    func testFailedMainSessionStaysVisibleOverOtherWorkUntilAcknowledged() async throws {
        let fixture = try PipelineDatabaseFixture(root: root)
        try fixture.thread("failed-main")
        try fixture.thread("working-main")
        let (monitor, pipe, store, clock) = await makePipeline()
        send(.stop, session: "failed-main", seq: 100, into: pipe)
        send(.toolStart(ToolInfo(name: "Read", toolUseID: "initial")),
             session: "working-main", seq: 200, into: pipe)
        _ = try await drained(pipe, store: store)

        try fixture.turn("failed-turn", thread: "failed-main", status: "failed", message: "API unavailable")
        await monitor.scanOnce()
        let failed = try await drained(pipe, store: store)
        XCTAssertEqual(failed.state, .error)
        XCTAssertEqual(failed.primary?.id, "codex:failed-main")
        XCTAssertEqual(failed.primary?.waitingText, "API unavailable")
        let errorID = try XCTUnwrap(failed.primary?.errorID)

        clock.advance(120)
        let latestTool = ToolInfo(name: "exec_command", summary: "current work", toolUseID: "latest")
        send(.toolStart(latestTool), session: "working-main", seq: 201, into: pipe)
        let retained = try await drained(pipe, store: store)
        await store.tick()
        XCTAssertEqual(retained.state, .error)
        XCTAssertEqual(retained.primary?.errorID, errorID)

        await store.acknowledgeError(sessionID: "codex:failed-main", errorID: errorID)
        let running = await store.current
        XCTAssertEqual(running.state, .toolRunning)
        XCTAssertEqual(running.primary?.id, "codex:working-main")
        XCTAssertEqual(running.primary?.tool, latestTool)

        await monitor.scanOnce()
        let repeatedScan = try await drained(pipe, store: store)
        XCTAssertEqual(repeatedScan.state, .toolRunning, "A previously acknowledged failed turn must not reappear")
        XCTAssertNil(repeatedScan.sessions.first { $0.id == "codex:failed-main" }?.errorID)

        try fixture.turn("new-failed-turn", thread: "failed-main", status: "failed", message: "New failure")
        await monitor.scanOnce()
        let newFailure = try await drained(pipe, store: store)
        XCTAssertEqual(newFailure.state, .error)
        XCTAssertEqual(newFailure.primary?.waitingText, "New failure")
        XCTAssertNotEqual(newFailure.primary?.errorID, errorID)
    }

    func testDelayedDatabaseErrorPreservesSameSessionProgressAndHookOrdering() async throws {
        let fixture = try PipelineDatabaseFixture(root: root)
        try fixture.thread("main")
        try fixture.turn("turn", thread: "main", status: "inProgress")
        let (monitor, pipe, store, _) = await makePipeline()
        let nextTool = ToolInfo(name: "Read", summary: "new turn", toolUseID: "next")
        send(.promptSubmit, session: "main", seq: 100, into: pipe)
        send(.toolStart(nextTool), session: "main", seq: 200, into: pipe)
        _ = try await drained(pipe, store: store)

        try fixture.turn("turn", thread: "main", status: "failed", message: "Previous request failed")
        await monitor.scanOnce()
        let failure = try await drained(pipe, store: store)
        XCTAssertEqual(failure.state, .error)
        let errorID = try XCTUnwrap(failure.primary?.errorID)

        let newerTool = ToolInfo(name: "exec_command", summary: "more recent work", toolUseID: "newer")
        send(.toolStart(newerTool), session: "main", seq: 201, into: pipe)
        let stillFailed = try await drained(pipe, store: store)
        XCTAssertEqual(stillFailed.state, .error)
        XCTAssertEqual(stillFailed.primary?.errorID, errorID)

        await store.acknowledgeError(sessionID: "codex:main", errorID: errorID)
        let resumed = await store.current
        XCTAssertEqual(resumed.state, .toolRunning)
        XCTAssertEqual(resumed.primary?.tool, newerTool)

        send(.stop, session: "main", seq: 202, into: pipe)
        let done = try await drained(pipe, store: store)
        XCTAssertEqual(done.state, .done, "Error observation must not interfere with subsequent hook sequence ordering")
    }

    func testChildFailuresAndNonFailureStatusesDoNotEnterThePetPipeline() async throws {
        let fixture = try PipelineDatabaseFixture(root: root)
        try fixture.thread("main")
        try fixture.thread("child", source: "{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"main\"}}}")
        try fixture.thread("attached", attachedParent: "main")
        let (monitor, pipe, store, _) = await makePipeline()
        send(.toolStart(ToolInfo(name: "Read", toolUseID: "running")),
             session: "main", seq: 100, into: pipe)
        _ = try await drained(pipe, store: store)

        try fixture.turn("child-error", thread: "child", status: "failed", message: "Child failed")
        try fixture.turn("attached-error", thread: "attached", status: "failed", message: "Attached failed")
        try fixture.turn("interrupted", thread: "main", status: "interrupted", message: "Interrupted")
        try fixture.turn("completed", thread: "main", status: "completed")
        await monitor.scanOnce()
        let snapshot = try await drained(pipe, store: store)
        XCTAssertEqual(snapshot.state, .toolRunning)
        XCTAssertEqual(snapshot.sessions.map(\.id), ["codex:main"])
        XCTAssertTrue(snapshot.sessions.allSatisfy { $0.errorID == nil })
    }

    private func makePipeline() async -> (CodexErrorMonitor, EventPipe, StateStore, FakeClock) {
        let pipe = EventPipe()
        let clock = FakeClock()
        let store = StateStore(now: { clock.now })
        let consumer = Task { await store.consume(pipe) }
        let monitor = CodexErrorMonitor(codexHome: root,
                                        onEvent: { pipe.send($0) },
                                        onIssue: { issue in
                                            if let issue { XCTFail("Unexpected database issue: \(issue)") }
                                        })
        pipes.append(pipe)
        consumers.append(consumer)
        monitors.append(monitor)
        await monitor.start()
        return (monitor, pipe, store, clock)
    }

    private func send(_ kind: PetEventKind, session: String, seq: UInt64, into pipe: EventPipe) {
        pipe.send(PetEvent(sessionID: "codex:\(session)", seq: seq, kind: kind, cwd: "/tmp/\(session)"))
    }

    private func drained(_ pipe: EventPipe, store: StateStore) async throws -> PetSnapshot {
        let deadline = Date().addingTimeInterval(3)
        while pipe.queueLength > 0 {
            guard Date() < deadline else { throw PipelineTestError.pipeDidNotDrain }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        // consume() decrements and ingests synchronously on StateStore; this actor read
        // therefore observes the final ingested event even if the count changed just now.
        return await store.current
    }
}

private enum PipelineTestError: Error {
    case pipeDidNotDrain
    case sqlite(Int32)
}

private final class PipelineDatabaseFixture {
    private let history: OpaquePointer
    private let state: OpaquePointer

    init(root: URL) throws {
        history = try Self.open(root.appendingPathComponent("thread_history_1.sqlite"))
        do {
            state = try Self.open(root.appendingPathComponent("state_5.sqlite"))
        } catch {
            sqlite3_close(history)
            throw error
        }
        try execute(history, """
            CREATE TABLE thread_turns (
              thread_id TEXT NOT NULL, turn_id TEXT NOT NULL, status TEXT NOT NULL,
              error_json TEXT, completed_at INTEGER, PRIMARY KEY(thread_id, turn_id)
            )
            """)
        try execute(state, """
            CREATE TABLE threads (
              id TEXT PRIMARY KEY, source TEXT NOT NULL, cwd TEXT NOT NULL,
              attached_thread_parent_id TEXT
            )
            """)
    }

    deinit {
        sqlite3_close(history)
        sqlite3_close(state)
    }

    func thread(_ id: String, source: String = "vscode", attachedParent: String? = nil) throws {
        try execute(state, "INSERT INTO threads VALUES (?1, ?2, ?3, ?4)",
                    values: [id, source, "/tmp/\(id)", attachedParent])
    }

    func turn(_ id: String, thread: String, status: String, message: String? = nil) throws {
        let errorJSON: String?
        if let message {
            let data = try JSONSerialization.data(withJSONObject: ["message": message])
            errorJSON = String(decoding: data, as: UTF8.self)
        } else {
            errorJSON = nil
        }
        try execute(history, """
            INSERT INTO thread_turns VALUES (?1, ?2, ?3, ?4, 1796815000)
            ON CONFLICT(thread_id, turn_id) DO UPDATE SET status = excluded.status, error_json = excluded.error_json
            """, values: [thread, id, status, errorJSON])
    }

    private static func open(_ url: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let code = sqlite3_open(url.path, &handle)
        guard code == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw PipelineTestError.sqlite(code)
        }
        return handle
    }

    private func execute(_ database: OpaquePointer, _ sql: String, values: [String?] = []) throws {
        var statement: OpaquePointer?
        let prepare = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepare == SQLITE_OK, let statement else { throw PipelineTestError.sqlite(prepare) }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let bound: Int32
            if let value {
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                bound = sqlite3_bind_text(statement, index, value, -1, transient)
            } else {
                bound = sqlite3_bind_null(statement, index)
            }
            guard bound == SQLITE_OK else { throw PipelineTestError.sqlite(bound) }
        }
        let stepped = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw PipelineTestError.sqlite(stepped) }
    }
}
