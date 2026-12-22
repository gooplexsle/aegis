import Foundation

public struct PetSnapshot: Sendable, Equatable {
    public var state: PetState
    public var stateSince: Date
    /// 驱动当前总状态的 session。
    public var primary: SessionInfo?
    public var sessions: [SessionInfo]
    public var errorRecords: [PetErrorRecord]
    public var completionRecords: [CompletionHistoryRecord]
    /// 工具事件计数（PreToolUse / PostToolUse 各 +1），UI 按增量触发敲键盘。
    public var toolPulse: Int
    /// 服务层提示（端口冲突等），非空时 UI 应提示。
    public var notice: String?

    public init(state: PetState, stateSince: Date, primary: SessionInfo?, sessions: [SessionInfo],
                toolPulse: Int, notice: String?, errorRecords: [PetErrorRecord] = [],
                completionRecords: [CompletionHistoryRecord] = []) {
        self.state = state
        self.stateSince = stateSince
        self.primary = primary
        self.sessions = sessions
        self.errorRecords = errorRecords
        self.completionRecords = completionRecords
        self.toolPulse = toolPulse
        self.notice = notice
    }

    public static let initial = PetSnapshot(state: .offline, stateSince: Date(), primary: nil,
                                            sessions: [], toolPulse: 0, notice: nil)
}

/// 状态中枢：每 session 一个状态机，聚合出总状态并做防抖。
public actor StateStore {
    public nonisolated let snapshots: AsyncStream<PetSnapshot>
    public nonisolated let messageEvents: AsyncStream<PetMessageEvent>
    private let continuation: AsyncStream<PetSnapshot>.Continuation
    private let messageContinuation: AsyncStream<PetMessageEvent>.Continuation
    private let now: @Sendable () -> Date
    private var rules: StateRules
    private var machines: [String: SessionMachine] = [:]
    private var sessionMembershipDirty = false
    private var dirtySessionIDs: Set<String> = []
    private var cachedSessions: [SessionInfo] = []
    private var cachedSessionIndices: [String: Int] = [:]
    private var cachedTop: SessionInfo?
    private var cachedPrimaries: [Int: SessionInfo] = [:]
    private var published = PetSnapshot.initial
    private var candidate: (state: PetState, since: Date)?
    private var toolPulse = 0
    private var notice: String?
    private var errorHistory: MessageHistory<PetErrorRecord>
    private var completionHistory: MessageHistory<CompletionHistoryRecord>
    private var wakeTask: Task<Void, Never>?
    private var scheduledWakeAt: Date?
    private var wakeGeneration: UInt64 = 0

    public init(rules: StateRules = StateRules(), now: @escaping @Sendable () -> Date = { Date() },
                errorHistoryURL: URL? = nil, completionHistoryURL: URL? = nil) {
        self.rules = rules
        self.now = now
        errorHistory = MessageHistory(url: errorHistoryURL, name: "错误记录")
        completionHistory = MessageHistory(url: completionHistoryURL, name: "完成记录")
        let loadIssue = Self.combinedNotice(errorHistory.issue, completionHistory.issue)
        let initial = PetSnapshot(state: .offline, stateSince: Date(), primary: nil,
                                  sessions: [], toolPulse: 0, notice: loadIssue,
                                  errorRecords: errorHistory.records, completionRecords: completionHistory.records)
        self.published = initial
        var cont: AsyncStream<PetSnapshot>.Continuation!
        snapshots = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont = $0 }
        continuation = cont
        continuation.yield(initial)
        var messageCont: AsyncStream<PetMessageEvent>.Continuation!
        messageEvents = AsyncStream(bufferingPolicy: .unbounded) { messageCont = $0 }
        messageContinuation = messageCont
    }

    deinit { wakeTask?.cancel() }

    /// 持续消费事件管道。
    public func consume(_ pipe: EventPipe) async {
        for await event in pipe.stream {
            pipe.didConsume()
            ingest(event)
        }
    }

    public func ingest(_ event: PetEvent) {
        if case .errorObserved(_, let tool) = event.kind, tool?.name == "Subagent" { return }
        let time = now()
        let expiredSession = machines[event.sessionID]?.shouldRemove(at: time, rules: rules) == true
        if expiredSession {
            machines[event.sessionID] = nil
            sessionMembershipDirty = true
        }
        if case .subagentStop = event.kind {
            guard var machine = machines[event.sessionID] else {
                if expiredSession { refresh(at: time, immediately: true) }
                return
            }
            let displayChanged = machine.apply(event, rules: rules, now: time)
            machines[event.sessionID] = machine
            if displayChanged {
                dirtySessionIDs.insert(event.sessionID)
                refresh(at: time, immediately: true)
            }
            return
        }
        let isNewSession = machines[event.sessionID] == nil
        if isNewSession {
            machines[event.sessionID] = SessionMachine(id: event.sessionID, cwd: event.cwd, now: time)
        }
        let previousInfo = machines[event.sessionID]?.displayInfo
        let displayChanged = machines[event.sessionID]?.apply(event, rules: rules, now: time) == true
        guard let displayedInfo = machines[event.sessionID]?.displayInfo else { return }
        if isNewSession { sessionMembershipDirty = true }
        if displayChanged { dirtySessionIDs.insert(event.sessionID) }
        if let errorID = displayedInfo.pendingErrorID, errorID != previousInfo?.pendingErrorID,
           appendErrorRecord(from: displayedInfo, sessionID: event.sessionID, errorID: errorID) {
            messageContinuation.yield(.error(displayedInfo, errorID))
        }
        if let completedAt = displayedInfo.lastCompletedTurnAt, completedAt != previousInfo?.lastCompletedTurnAt {
            let record = CompletionHistoryRecord(sessionID: event.sessionID,
                                                 project: displayedInfo.project,
                                                 completedAt: completedAt,
                                                 title: displayedInfo.title)
            completionHistory.prepend(record)
            messageContinuation.yield(.completion(displayedInfo, completedAt))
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
        // Deduplication and model-request watermarks can change without changing
        // either the visible session list or a deadline. Avoid rebuilding a
        // snapshot and scanning every machine for these internal-only updates.
        if isNewSession || displayChanged || event.kind.isToolPulse {
            refresh(at: time, immediately: refreshImmediately)
        }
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
        dirtySessionIDs.insert(sessionID)
        let time = now()
        advanceMachines(at: time)
        refresh(at: time, immediately: true)
    }

    public func deleteErrorRecord(id: UUID) {
        deleteErrorRecords(ids: [id])
    }

    public func deleteErrorRecords(ids: Set<UUID>) {
        deleteMessages(errorIDs: ids, completionIDs: [])
    }

    /// Only delete records present when the user clicked. A newer reminder can
    /// already be pending in the same session by the time the action arrives.
    public func deleteMessages(errorIDs: Set<UUID>, completionIDs: Set<UUID>) {
        let removedErrors = errorHistory.remove(ids: errorIDs) { record in
            if machines[record.sessionID]?.acknowledgeError(errorID: record.id) == true {
                dirtySessionIDs.insert(record.sessionID)
            }
        }
        let removedCompletions = completionHistory.remove(ids: completionIDs)
        guard removedErrors || removedCompletions else { return }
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
            if machines[key]?.shouldRemove(at: time, rules: rules) == true {
                machines[key] = nil
                sessionMembershipDirty = true
            } else {
                let previousErrorID = machines[key]?.displayInfo.pendingErrorID
                if machines[key]?.tick(rules: rules, now: time) == true {
                    dirtySessionIDs.insert(key)
                    if let displayedInfo = machines[key]?.displayInfo,
                       let errorID = displayedInfo.pendingErrorID, errorID != previousErrorID,
                       appendErrorRecord(from: displayedInfo, sessionID: key, errorID: errorID) {
                        messageContinuation.yield(.error(displayedInfo, errorID))
                    }
                }
            }
        }
    }

    // MARK: - 聚合与防抖

    private func refresh(at time: Date, immediately: Bool = false) {
        refreshSessionCache()
        let sessions = cachedSessions
        let top = cachedTop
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

        let primary = cachedPrimaries[state.rawValue] ?? top
        let combinedNotice = Self.combinedNotice(notice, errorHistory.issue, completionHistory.issue)
        let next = PetSnapshot(state: state, stateSince: since, primary: primary, sessions: sessions,
                               toolPulse: toolPulse, notice: combinedNotice, errorRecords: errorHistory.records,
                               completionRecords: completionHistory.records)
        if next != published {
            published = next
            continuation.yield(next)
        }
        scheduleWake(after: time)
    }

    private func refreshSessionCache() {
        guard sessionMembershipDirty || !dirtySessionIDs.isEmpty else { return }
        if sessionMembershipDirty {
            cachedSessions = machines.values.map(\.displayInfo).sorted { $0.startedAt < $1.startedAt }
            cachedSessionIndices = Dictionary(uniqueKeysWithValues:
                cachedSessions.enumerated().map { ($0.element.id, $0.offset) })
            sessionMembershipDirty = false
            cachedPrimaries.removeAll(keepingCapacity: true)
            for session in cachedSessions { considerAsPrimary(session) }
        } else {
            // Existing sessions never change startedAt. Replace only their display
            // values in the already-ordered array instead of mapping/sorting all machines.
            for id in dirtySessionIDs {
                guard let index = cachedSessionIndices[id], let machine = machines[id] else { continue }
                let previous = cachedSessions[index]
                let updated = machine.displayInfo
                cachedSessions[index] = updated
                if cachedPrimaries[previous.state.rawValue]?.id == id,
                   previous.state != updated.state || previous.stateSince != updated.stateSince {
                    if let replacement = bestSession(in: previous.state) {
                        cachedPrimaries[previous.state.rawValue] = replacement
                    } else {
                        cachedPrimaries[previous.state.rawValue] = nil
                    }
                }
                considerAsPrimary(updated)
            }
        }
        dirtySessionIDs.removeAll(keepingCapacity: true)
        cachedTop = cachedPrimaries.values.max { lhs, rhs in
            lhs.state == rhs.state ? lhs.stateSince < rhs.stateSince : lhs.state < rhs.state
        }
    }

    private func considerAsPrimary(_ session: SessionInfo) {
        let key = session.state.rawValue
        guard let existing = cachedPrimaries[key] else {
            cachedPrimaries[key] = session
            return
        }
        let firstInSessionOrder = session.stateSince == existing.stateSince
            && (cachedSessionIndices[session.id] ?? .max) < (cachedSessionIndices[existing.id] ?? .max)
        if existing.id == session.id || existing.stateSince < session.stateSince || firstInSessionOrder {
            cachedPrimaries[key] = session
        }
    }

    private func bestSession(in state: PetState) -> SessionInfo? {
        var best: SessionInfo?
        for session in cachedSessions where session.state == state {
            if best == nil || best!.stateSince < session.stateSince { best = session }
        }
        return best
    }

    @discardableResult
    private func appendErrorRecord(from info: SessionInfo, sessionID: String, errorID: UUID) -> Bool {
        guard !errorHistory.records.contains(where: { $0.id == errorID }) else { return false }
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
        errorHistory.prepend(record)
        return true
    }

    private static func combinedNotice(_ notices: String?...) -> String? {
        let messages = notices.compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: "；")
    }

    private func scheduleWake(after time: Date) {
        var next: Date?
        for machine in machines.values {
            guard let deadline = machine.nextDeadline(rules: rules) else { continue }
            if next == nil || deadline < next! { next = deadline }
        }
        if let candidate {
            let dwellEnd = published.stateSince.addingTimeInterval(published.state.minDwell)
            let candidateEnd = max(dwellEnd, candidate.since.addingTimeInterval(rules.settle))
            if next == nil || candidateEnd < next! { next = candidateEnd }
        }
        guard let next else {
            if scheduledWakeAt != nil || wakeTask != nil {
                wakeTask?.cancel()
                wakeTask = nil
                scheduledWakeAt = nil
                wakeGeneration &+= 1
            }
            return
        }
        guard scheduledWakeAt != next else { return }
        wakeTask?.cancel()
        wakeGeneration &+= 1
        let generation = wakeGeneration
        let delay = max(0.01, next.timeIntervalSince(time)) + 0.005
        scheduledWakeAt = next
        wakeTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            catch { return }
            guard !Task.isCancelled else { return }
            await self?.fireWake(at: next, generation: generation)
        }
    }

    private func fireWake(at deadline: Date, generation: UInt64) {
        guard scheduledWakeAt == deadline, wakeGeneration == generation else { return }
        scheduledWakeAt = nil
        wakeTask = nil
        tick()
    }
}

private struct MessageHistory<Record: Identifiable & Codable> where Record.ID == UUID {
    private let url: URL?
    private let name: String
    private(set) var records: [Record] = []
    private(set) var issue: String?

    init(url: URL?, name: String) {
        self.name = name
        if let url, FileManager.default.fileExists(atPath: url.path) {
            do {
                records = try JSONDecoder().decode([Record].self, from: Data(contentsOf: url))
            } catch {
                issue = "\(name)读取失败：\(error.localizedDescription)"
                self.url = nil
                return
            }
        }
        self.url = url
    }

    mutating func prepend(_ record: Record) {
        records.insert(record, at: 0)
        persist()
    }

    mutating func remove(ids: Set<UUID>, onRemove: (Record) -> Void = { _ in }) -> Bool {
        guard !ids.isEmpty else { return false }
        let previousCount = records.count
        records.removeAll { record in
            guard ids.contains(record.id) else { return false }
            onRemove(record)
            return true
        }
        guard records.count != previousCount else { return false }
        persist()
        return true
    }

    private mutating func persist() {
        guard let url else { return }
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try SecureFile.write(try encoder.encode(records), to: url, mode: 0o600)
            issue = nil
        } catch {
            issue = "\(name)保存失败：\(error.localizedDescription)"
        }
    }
}

private extension PetEventKind {
    var isToolPulse: Bool {
        switch self {
        case .toolStart, .toolEnd: return true
        default: return false
        }
    }
}
