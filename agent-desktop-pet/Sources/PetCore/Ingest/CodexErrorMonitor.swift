import Foundation
import SQLite3

/// Supplements Codex hooks with terminal turn failures persisted by Codex itself.
/// Only main sessions are supported; the databases are always opened read-only.
public actor CodexErrorMonitor {
    private let codexHome: URL
    private let onEvent: @Sendable (PetEvent) -> Void
    private let onIssue: @Sendable (String?) -> Void
    private var pollingTask: Task<Void, Never>?
    private var runID: UUID?
    private var hasBaseline = false
    private var seenFailures = Set<FailureKey>()
    private var issue: String?

    public init(codexHome: URL,
                onEvent: @escaping @Sendable (PetEvent) -> Void,
                onIssue: @escaping @Sendable (String?) -> Void) {
        self.codexHome = codexHome
        self.onEvent = onEvent
        self.onIssue = onIssue
    }

    /// Establishes a fresh baseline on each enable, then checks once per second.
    public func start() {
        guard runID == nil else { return }
        let id = UUID()
        runID = id
        hasBaseline = false
        seenFailures.removeAll(keepingCapacity: true)
        scanOnce()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      let shouldContinue = await self?.scanIfRunning(id), shouldContinue else { return }
            }
        }
    }

    public func stop() {
        runID = nil
        pollingTask?.cancel()
        pollingTask = nil
        hasBaseline = false
        seenFailures.removeAll(keepingCapacity: true)
        reportIssue(nil)
    }

    deinit {
        pollingTask?.cancel()
    }

    private func scanIfRunning(_ id: UUID) -> Bool {
        guard runID == id else { return false }
        scanOnce()
        return true
    }

    /// Kept internal so tests can drive scans without waiting for the timer.
    func scanOnce() {
        guard runID != nil else { return }
        do {
            // Opening afresh also recovers when Codex creates or replaces a database.
            let history = try ReadOnlyDatabase(url: codexHome.appendingPathComponent("thread_history_1.sqlite"))
            let state = try ReadOnlyDatabase(url: codexHome.appendingPathComponent("state_5.sqlite"))
            let metadata = try state.prepare("""
                SELECT source, cwd, attached_thread_parent_id
                FROM threads WHERE id = ?1
                """)
            let failures = try history.prepare("""
                SELECT thread_id, turn_id FROM thread_turns
                WHERE status = 'failed' ORDER BY completed_at, thread_id, turn_id
                """)
            var keys: [FailureKey] = []
            while try failures.next() {
                guard let threadID = failures.text(0), let turnID = failures.text(1) else { continue }
                keys.append(FailureKey(threadID: threadID, turnID: turnID))
            }

            // Do not replay existing failures, including failures accumulated while disabled.
            // If a database is not ready yet, the first successful scan establishes this baseline.
            guard hasBaseline else {
                seenFailures = Set(keys)
                hasBaseline = true
                reportIssue(nil)
                return
            }

            let details = try history.prepare("""
                SELECT error_json FROM thread_turns
                WHERE thread_id = ?1 AND turn_id = ?2 AND status = 'failed'
                """)
            var observedKeys: [FailureKey] = []
            var events: [PetEvent] = []
            for key in keys where !seenFailures.contains(key) {
                try metadata.reset()
                try metadata.bind(key.threadID, at: 1)
                // Metadata can be persisted after history; leave the key pending and retry.
                guard try metadata.next() else { continue }
                let source = metadata.text(0) ?? ""
                let cwd = metadata.text(1)
                let attachedParentID = metadata.text(2)
                guard attachedParentID?.isEmpty != false, !Self.isSubagent(source) else {
                    observedKeys.append(key)
                    continue
                }

                try details.reset()
                try details.bind(key.threadID, at: 1)
                try details.bind(key.turnID, at: 2)
                guard try details.next() else { continue }
                let message = Self.errorMessage(details.text(0))
                events.append(PetEvent(sessionID: "codex:\(key.threadID)", seq: 0,
                                       kind: .errorObserved(message: message, tool: nil), cwd: cwd,
                                       dedupeKey: key.dedupeKey))
                observedKeys.append(key)
            }
            // Commit only after the whole scan succeeds, so a busy/read error cannot lose a turn.
            seenFailures.formUnion(observedKeys)
            reportIssue(nil)
            events.forEach(onEvent)
        } catch {
            reportIssue("Codex 错误监听暂不可用：\(error.localizedDescription)。将自动重试。")
        }
    }

    private func reportIssue(_ next: String?) {
        guard issue != next else { return }
        issue = next
        onIssue(next)
    }

    private static func isSubagent(_ source: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any] else {
            return false
        }
        return object.keys.contains("subagent")
    }

    private static func errorMessage(_ json: String?) -> String? {
        guard let json,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let message = object["message"] as? String else { return nil }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct FailureKey: Hashable {
    let threadID: String
    let turnID: String

    var dedupeKey: String {
        // Length prefixes keep the identity unambiguous even for IDs containing punctuation.
        "codex-failed-turn:\(threadID.utf8.count):\(threadID):\(turnID.utf8.count):\(turnID)"
    }
}

private struct CodexDatabaseError: LocalizedError {
    let database: String
    let code: Int32

    var errorDescription: String? {
        "无法读取 \(database)（SQLite \(code)）"
    }
}

private final class ReadOnlyDatabase {
    private let handle: OpaquePointer
    private let name: String

    init(url: URL) throws {
        name = url.lastPathComponent
        var opened: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard result == SQLITE_OK, let opened else {
            if let opened { sqlite3_close_v2(opened) }
            throw CodexDatabaseError(database: name, code: result)
        }
        handle = opened
        // A short grace period handles a writer finishing; persistent contention retries next tick.
        sqlite3_busy_timeout(handle, 100)
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    func prepare(_ sql: String) throws -> ReadOnlyStatement {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            if let statement { sqlite3_finalize(statement) }
            throw CodexDatabaseError(database: name, code: result)
        }
        return ReadOnlyStatement(handle: statement, database: name)
    }
}

private final class ReadOnlyStatement {
    private let handle: OpaquePointer
    private let database: String

    init(handle: OpaquePointer, database: String) {
        self.handle = handle
        self.database = database
    }

    deinit {
        sqlite3_finalize(handle)
    }

    func reset() throws {
        let result = sqlite3_reset(handle)
        guard result == SQLITE_OK else { throw CodexDatabaseError(database: database, code: result) }
        sqlite3_clear_bindings(handle)
    }

    func bind(_ value: String, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let result = sqlite3_bind_text(handle, index, value, -1, transient)
        guard result == SQLITE_OK else { throw CodexDatabaseError(database: database, code: result) }
    }

    func next() throws -> Bool {
        let result = sqlite3_step(handle)
        if result == SQLITE_ROW { return true }
        if result == SQLITE_DONE { return false }
        throw CodexDatabaseError(database: database, code: result)
    }

    func text(_ column: Int32) -> String? {
        guard sqlite3_column_type(handle, column) != SQLITE_NULL,
              let value = sqlite3_column_text(handle, column) else { return nil }
        return String(cString: value)
    }
}
