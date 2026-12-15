import Foundation

public struct PetSnapshot: Sendable, Equatable {
    public var state: PetState
    public var stateSince: Date
    /// 驱动当前总状态的 session。
    public var primary: SessionInfo?
    public var sessions: [SessionInfo]
    public var errorRecords: [PetErrorRecord]
    /// 工具事件计数（PreToolUse / PostToolUse 各 +1），UI 按增量触发敲键盘。
    public var toolPulse: Int
    /// 服务层提示（端口冲突等），非空时 UI 应提示。
    public var notice: String?

    public init(state: PetState, stateSince: Date, primary: SessionInfo?, sessions: [SessionInfo],
                toolPulse: Int, notice: String?, errorRecords: [PetErrorRecord] = []) {
        self.state = state
        self.stateSince = stateSince
        self.primary = primary
        self.sessions = sessions
        self.errorRecords = errorRecords
        self.toolPulse = toolPulse
        self.notice = notice
    }

    public static let initial = PetSnapshot(state: .offline, stateSince: Date(), primary: nil,
                                            sessions: [], toolPulse: 0, notice: nil)
}

/// 状态中枢：每 session 一个状态机，聚合出总状态并做防抖。
public actor StateStore {
    public nonisolated let snapshots: AsyncStream<PetSnapshot>
    private let continuation: AsyncStream<PetSnapshot>.Continuation
    private let now: @Sendable () -> Date
    private var rules: StateRules
    private var machines: [String: SessionMachine] = [:]
    private var published = PetSnapshot.initial
    private var candidate: (state: PetState, since: Date)?
    private var toolPulse = 0
    private var notice: String?
    private let errorHistoryURL: URL?
    private var errorRecords: [PetErrorRecord]
    private var errorHistoryIssue: String?
    /// A damaged or unreadable file is left untouched until a later app run.
    private var errorHistoryReadFailed = false
    private var wakeTask: Task<Void, Never>?

    public init(rules: StateRules = StateRules(), now: @escaping @Sendable () -> Date = { Date() },
                errorHistoryURL: URL? = nil) {
        self.rules = rules
        self.now = now
        self.errorHistoryURL = errorHistoryURL
        var loadedRecords: [PetErrorRecord] = []
        var loadIssue: String?
        var didFailLoading = false
        if let errorHistoryURL, FileManager.default.fileExists(atPath: errorHistoryURL.path) {
            do {
                let data = try Data(contentsOf: errorHistoryURL)
                loadedRecords = try JSONDecoder().decode([PetErrorRecord].self, from: data)
            } catch {
                loadIssue = "错误记录读取失败：\(error.localizedDescription)"
                didFailLoading = true
            }
        }
        self.errorRecords = loadedRecords
        self.errorHistoryIssue = loadIssue
        self.errorHistoryReadFailed = didFailLoading
        let initial = PetSnapshot(state: .offline, stateSince: Date(), primary: nil,
                                  sessions: [], toolPulse: 0, notice: loadIssue,
                                  errorRecords: loadedRecords)
        self.published = initial
        var cont: AsyncStream<PetSnapshot>.Continuation!
        snapshots = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont = $0 }
        continuation = cont
        continuation.yield(initial)
    }

    /// 持续消费事件管道。
    public func consume(_ pipe: EventPipe) async {
        for await event in pipe.stream {
            pipe.didConsume()
            ingest(event)
        }
    }

    public func ingest(_ event: PetEvent) {
        let time = now()
        var machine = machines[event.sessionID] ?? SessionMachine(id: event.sessionID, cwd: event.cwd, now: time)
        let previousPendingErrorID = machine.displayInfo.pendingErrorID
        _ = machine.apply(event, rules: rules, now: time)
        let displayedInfo = machine.displayInfo
        machines[event.sessionID] = machine
        if let errorID = displayedInfo.pendingErrorID, errorID != previousPendingErrorID {
            appendErrorRecord(from: displayedInfo, sessionID: event.sessionID, errorID: errorID)
        }
        let refreshImmediately: Bool
        switch event.kind {
        case .toolStart, .toolEnd:
            toolPulse += 1
            refreshImmediately = false
        case .promptSubmit, .modelRequestStart, .modelRequestResult,
             .subagentStart, .subagentStop, .compactStart, .compactEnd:
            refreshImmediately = true
        default:
            refreshImmediately = false
        }
        refresh(at: time, immediately: refreshImmediately)
    }

    public func update(rules: StateRules) {
        self.rules = rules
        refresh(at: now())
    }

    public func setNotice(_ text: String?) {
        notice = text
        refresh(at: now())
    }

    public var current: PetSnapshot { published }

    /// 只确认用户实际看到的那次错误，随后立即展示各会话的最新状态。
    public func acknowledgeError(sessionID: String, errorID: UUID) {
        guard machines[sessionID]?.acknowledgeError(errorID: errorID) == true else { return }
        let time = now()
        advanceMachines(at: time)
        refresh(at: time, immediately: true)
    }

    public func deleteErrorRecord(id: UUID) {
        deleteErrorRecords(ids: [id])
    }

    /// Only delete records present when the user clicked. A newer reminder can
    /// already be pending in the same session by the time the action arrives.
    public func deleteErrorRecords(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let previousCount = errorRecords.count
        errorRecords.removeAll { record in
            guard ids.contains(record.id) else { return false }
            _ = machines[record.sessionID]?.acknowledgeError(errorID: record.id)
            return true
        }
        guard errorRecords.count != previousCount else { return }
        persistErrorRecords()
        refresh(at: now(), immediately: true)
    }

    /// 定时器或测试调用：推进超时与防抖。
    public func tick() {
        let time = now()
        advanceMachines(at: time)
        refresh(at: time)
    }

    private func advanceMachines(at time: Date) {
        for key in machines.keys {
            if let removeAt = machines[key]?.removeAt, time >= removeAt {
                machines[key] = nil
            } else {
                _ = machines[key]?.tick(rules: rules, now: time)
            }
        }
    }

    // MARK: - 聚合与防抖

    private func refresh(at time: Date, immediately: Bool = false) {
        let sessions = machines.values.map(\.displayInfo).sorted { $0.startedAt < $1.startedAt }
        let top = sessions.max { lhs, rhs in
            lhs.state == rhs.state ? lhs.stateSince < rhs.stateSince : lhs.state < rhs.state
        }
        let raw = top?.state ?? .offline
        var state = published.state
        var since = published.stateSince

        if raw == state {
            candidate = nil
        } else if immediately || raw > state || !raw.isWorking {
            // 升级立即生效；降到 done / idle / offline 这类"明确结果"也立即生效（Stop、Esc、SessionEnd 都是确定事件）。
            // 只有工作态之间的降级（toolRunning → thinking 等）才防抖，避免连续工具调用时闪烁。
            state = raw
            since = time
            candidate = nil
        } else {
            if candidate?.state != raw { candidate = (raw, time) }
            let dwellOK = time.timeIntervalSince(since) >= state.minDwell
            let settled = time.timeIntervalSince(candidate!.since) >= rules.settle
            if dwellOK && settled {
                state = raw
                since = time
                candidate = nil
            }
        }

        let primary = sessions.filter { $0.state == state }.max { $0.stateSince < $1.stateSince } ?? top
        let combinedNotice: String?
        if let notice, let errorHistoryIssue {
            combinedNotice = "\(notice)；\(errorHistoryIssue)"
        } else {
            combinedNotice = notice ?? errorHistoryIssue
        }
        let next = PetSnapshot(state: state, stateSince: since, primary: primary, sessions: sessions,
                               toolPulse: toolPulse, notice: combinedNotice, errorRecords: errorRecords)
        if next != published {
            published = next
            continuation.yield(next)
        }
        scheduleWake(after: time)
    }

    private func appendErrorRecord(from info: SessionInfo, sessionID: String, errorID: UUID) {
        guard !errorRecords.contains(where: { $0.id == errorID }) else { return }
        let message = info.pendingErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = PetErrorRecord(
            id: errorID,
            sessionID: sessionID,
            project: info.project,
            source: info.pendingErrorSource,
            agentID: info.pendingErrorAgentID,
            agentType: info.pendingErrorAgentType,
            message: (message?.isEmpty == false ? message : nil) ?? "Codex 会话执行失败，未提供详细错误。",
            occurredAt: info.pendingErrorOccurredAt ?? now()
        )
        errorRecords.insert(record, at: 0)
        persistErrorRecords()
    }

    private func persistErrorRecords() {
        guard let errorHistoryURL, !errorHistoryReadFailed else { return }
        do {
            let directory = errorHistoryURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try SecureFile.write(try encoder.encode(errorRecords), to: errorHistoryURL, mode: 0o600)
            errorHistoryIssue = nil
        } catch {
            errorHistoryIssue = "错误记录保存失败：\(error.localizedDescription)"
        }
    }

    private func scheduleWake(after time: Date) {
        var dates = machines.values.compactMap { $0.nextDeadline(rules: rules) }
        if let candidate {
            let dwellEnd = published.stateSince.addingTimeInterval(published.state.minDwell)
            dates.append(max(dwellEnd, candidate.since.addingTimeInterval(rules.settle)))
        }
        wakeTask?.cancel()
        guard let next = dates.min() else { return }
        let delay = max(0.01, next.timeIntervalSince(time)) + 0.005
        wakeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.tick()
        }
    }
}
