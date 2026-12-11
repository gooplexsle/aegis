import Foundation

/// 单个 session 的状态机。纯值类型，时间由调用方传入，便于测试。
struct SessionMachine {
    private(set) var info: SessionInfo
    private var openTools: Set<String> = []
    private var closedTools = BoundedSet(capacity: 256)
    private var seenKeys = BoundedSet(capacity: 512)
    private var lastSeq: UInt64 = 0
    /// 定时自动转移：到点切到 `to`。
    private var timer: (at: Date, to: PetState)?
    private var removalDeadline: Date?
    private var pendingError: PendingError?

    private struct PendingError {
        let id = UUID()
        let occurredAt: Date
        let message: String?
        let tool: ToolInfo?
    }

    /// 未确认错误只覆盖展示，底层状态继续接收事件；等待用户操作仍保持原有优先级。
    var displayInfo: SessionInfo {
        guard let pendingError else { return info }
        var displayed = info
        displayed.hasPendingError = true
        displayed.pendingErrorID = pendingError.id
        displayed.pendingErrorMessage = pendingError.message
        guard info.state < .error else { return displayed }
        displayed.state = .error
        displayed.stateSince = pendingError.occurredAt
        displayed.waitingText = pendingError.message
        displayed.tool = pendingError.tool
        displayed.errorID = pendingError.id
        return displayed
    }

    /// 会话已结束也要保留未确认的错误，同时避免反复调度已过期的删除期限。
    var removeAt: Date? { pendingError == nil ? removalDeadline : nil }

    init(id: String, cwd: String?, now: Date) {
        info = SessionInfo(id: id, cwd: cwd, now: now)
    }

    mutating func acknowledgeError(errorID: UUID) -> Bool {
        guard pendingError?.id == errorID else { return false }
        pendingError = nil
        return true
    }

    /// 应用事件，返回展示信息是否变化。
    mutating func apply(_ event: PetEvent, rules: StateRules, now: Date) -> Bool {
        if let key = event.dedupeKey {
            if seenKeys.contains(key) { return false }
            seenKeys.insert(key)
        }
        let before = displayInfo
        // A supplemental failure may be the first event carrying the project
        // path for an already-known session. Keep project identity current
        // without treating the failure as fresh activity.
        if let cwd = event.cwd, !cwd.isEmpty { info.cwd = cwd }
        if case .errorObserved = event.kind {
            // 文件等补充来源可能晚于后续 hook 到达，只锁存提醒。
            // 不刷新活跃时间、hook 序号、当前工具、定时转移或离线删除期限。
            transition(for: event.kind, rules: rules, now: now)
            return displayInfo != before
        }
        if let term = event.terminal { info.terminal = Self.merge(info.terminal, term) }
        info.lastEventAt = now
        record(event, now: now)

        // 乱序：比已生效事件更旧的，只记录不驱动状态。
        if event.seq != 0 {
            if event.seq < lastSeq { return displayInfo != before }
            lastSeq = event.seq
        }
        transition(for: event.kind, rules: rules, now: now)
        return displayInfo != before
    }

    /// 处理定时转移与超时，返回是否变化。
    mutating func tick(rules: StateRules, now: Date) -> Bool {
        if let timer, now >= timer.at {
            self.timer = nil
            set(timer.to, now: now)
            return true
        }
        if info.state.isWorking, now.timeIntervalSince(info.lastEventAt) >= rules.inactivityTimeout {
            openTools.removeAll()
            set(.idle, now: now)
            return true
        }
        return false
    }

    func nextDeadline(rules: StateRules) -> Date? {
        var dates: [Date] = []
        if let timer { dates.append(timer.at) }
        if let removeAt { dates.append(removeAt) }
        if info.state.isWorking {
            dates.append(info.lastEventAt.addingTimeInterval(rules.inactivityTimeout))
        }
        return dates.min()
    }

    // MARK: - 转移表（见 docs/M0-architecture.md §6）

    private mutating func transition(for kind: PetEventKind, rules: StateRules, now: Date) {
        let waiting = info.state.isWaiting
        switch kind {
        case .sessionStart:
            removalDeadline = nil
            set(.idle, now: now)
        case .promptSubmit:
            openTools.removeAll()
            set(.thinking, now: now)
        case .toolStart(let tool):
            if let id = tool.toolUseID {
                if closedTools.contains(id) { return }
                openTools.insert(id)
            }
            if tool.name == "AskUserQuestion" {
                info.tool = tool
                info.waitingText = tool.summary
                set(.waitingInput, now: now)
            } else if !waiting {
                info.tool = tool
                set(.toolRunning, now: now)
            }
        case .toolEnd(let id):
            closeTool(id)
            if waiting || info.state == .toolRunning {
                set(openTools.isEmpty ? .thinking : .toolRunning, now: now)
            }
        case .interrupt:
            openTools.removeAll()
            set(.idle, now: now)
        case .permissionRequest(let tool):
            info.tool = tool
            info.waitingText = Self.describe(tool)
            set(.waitingApproval, now: now)
        case .askUser(let text):
            info.waitingText = text
            set(.waitingInput, now: now)
        case .message(let final):
            guard !waiting else { return }
            set(.streaming, now: now, then: final ? (rules.streamFinalHold, .thinking) : nil)
        case .stop:
            openTools.removeAll()
            set(.done, now: now, then: (rules.doneHold, .idle))
        case .errorObserved(let message, let tool):
            pendingError = PendingError(occurredAt: now, message: message, tool: tool)
        case .retryObserved(let message):
            // A retry proves the preceding attempt failure is being handled.
            // Clear its transient alert and show retry activity instead.
            pendingError = nil
            set(.retrying, now: now)
            info.waitingText = message
        case .sessionEnd:
            openTools.removeAll()
            set(.offline, now: now)
            removalDeadline = now.addingTimeInterval(rules.offlineRemoveAfter)
        }
    }

    static func merge(_ old: TerminalIdentity?, _ new: TerminalIdentity) -> TerminalIdentity {
        guard var merged = old else { return new }
        merged.termProgram = new.termProgram ?? merged.termProgram
        merged.termSessionID = new.termSessionID ?? merged.termSessionID
        merged.itermSessionID = new.itermSessionID ?? merged.itermSessionID
        merged.tmuxPane = new.tmuxPane ?? merged.tmuxPane
        merged.tty = new.tty ?? merged.tty
        merged.ghosttySurfaceID = new.ghosttySurfaceID ?? merged.ghosttySurfaceID
        merged.pid = new.pid ?? merged.pid
        return merged
    }

    private mutating func closeTool(_ id: String?) {
        guard let id else { return }
        openTools.remove(id)
        closedTools.insert(id)
    }

    private mutating func set(_ state: PetState, now: Date, then: (TimeInterval, PetState)? = nil) {
        timer = then.map { (now.addingTimeInterval($0.0), $0.1) }
        if state != .offline { removalDeadline = nil }
        guard state != info.state else { return }
        if !state.isWaiting, state != .error { info.waitingText = nil }
        info.state = state
        info.stateSince = now
    }

    private mutating func record(_ event: PetEvent, now: Date) {
        let stamp = Self.timeFormatter.string(from: now)
        var line = "\(stamp) \(event.kind.name)"
        if case .toolStart(let tool) = event.kind, !tool.summary.isEmpty { line += " · \(tool.summary.prefix(60))" }
        info.recent.append(line)
        if info.recent.count > 10 { info.recent.removeFirst(info.recent.count - 10) }
    }

    static func describe(_ tool: ToolInfo) -> String {
        tool.summary.isEmpty ? tool.name : "\(tool.name) \(tool.summary)"
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

/// 有容量上限的集合（先进先出淘汰），用于幂等键与已关闭的 tool_use_id。
struct BoundedSet {
    private var order: [String] = []
    private var set: Set<String> = []
    let capacity: Int

    init(capacity: Int) { self.capacity = capacity }

    func contains(_ key: String) -> Bool { set.contains(key) }

    mutating func insert(_ key: String) {
        guard set.insert(key).inserted else { return }
        order.append(key)
        if order.count > capacity { set.remove(order.removeFirst()) }
    }
}
