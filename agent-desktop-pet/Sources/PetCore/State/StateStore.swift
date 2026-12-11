import Foundation

public struct PetSnapshot: Sendable, Equatable {
    public var state: PetState
    public var stateSince: Date
    /// 驱动当前总状态的 session。
    public var primary: SessionInfo?
    public var sessions: [SessionInfo]
    /// 工具事件计数（PreToolUse / PostToolUse 各 +1），UI 按增量触发敲键盘。
    public var toolPulse: Int
    /// 服务层提示（端口冲突等），非空时 UI 应提示。
    public var notice: String?

    public init(state: PetState, stateSince: Date, primary: SessionInfo?, sessions: [SessionInfo],
                toolPulse: Int, notice: String?) {
        self.state = state
        self.stateSince = stateSince
        self.primary = primary
        self.sessions = sessions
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
    private var wakeTask: Task<Void, Never>?

    public init(rules: StateRules = StateRules(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.rules = rules
        self.now = now
        var cont: AsyncStream<PetSnapshot>.Continuation!
        snapshots = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont = $0 }
        continuation = cont
        continuation.yield(published)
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
        _ = machine.apply(event, rules: rules, now: time)
        machines[event.sessionID] = machine
        switch event.kind {
        case .toolStart, .toolEnd: toolPulse += 1
        default: break
        }
        refresh(at: time)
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
        let next = PetSnapshot(state: state, stateSince: since, primary: primary, sessions: sessions,
                               toolPulse: toolPulse, notice: notice)
        if next != published {
            published = next
            continuation.yield(next)
        }
        scheduleWake(after: time)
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
