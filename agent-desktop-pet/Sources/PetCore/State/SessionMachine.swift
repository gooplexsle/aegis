import Foundation

/// 单个 session 的状态机。纯值类型，时间由调用方传入，便于测试。
struct SessionMachine {
    private(set) var info: SessionInfo
    private var openTools: Set<String> = []
    private var closedTools = BoundedSet(capacity: 256)
    private var seenKeys = BoundedSet(capacity: 512)
    private var lastSeq: UInt64 = 0
    /// Model hooks are asynchronous, so their delivery order and transport timestamps
    /// cannot establish which attempt is current. Keep a bounded per-request watermark.
    private var modelRequestProgress: [String: ModelRequestProgress] = [:]
    private var modelRequestOrder: [String] = []
    /// 定时自动转移：到点切到 `to`。
    private var timer: (at: Date, to: PetState)?
    private var removalDeadline: Date?
    private var pendingError: PendingError?
    /// Attempts remain provisional until the turn ends or its existing inactivity timeout expires.
    private var provisionalModelError: PendingError?
    private var finalizedModelFailureInTurn = false

    private static let modelRequestProgressLimit = 128

    private struct ModelRequestProgress {
        let attempt: Int
        let isTerminal: Bool
    }

    private struct PendingError {
        let id = UUID()
        let occurredAt: Date
        let message: String?
        let tool: ToolInfo?
        let modelRequestID: String?
        let modelRequestAttempt: Int
        let source: PetErrorSource
        let agentID: String?
        let agentType: String?
    }

    /// 未确认错误只覆盖展示，底层状态继续接收事件；等待用户操作仍保持原有优先级。
    var displayInfo: SessionInfo {
        guard let pendingError else { return info }
        var displayed = info
        displayed.hasPendingError = true
        displayed.pendingErrorID = pendingError.id
        displayed.pendingErrorMessage = pendingError.message
        displayed.pendingErrorSource = pendingError.source
        displayed.pendingErrorAgentID = pendingError.agentID
        displayed.pendingErrorAgentType = pendingError.agentType
        displayed.pendingErrorOccurredAt = pendingError.occurredAt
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

    func shouldRemove(at time: Date, rules: StateRules) -> Bool {
        guard let deadline = retirementDeadline(rules: rules) else { return false }
        return time >= deadline
    }

    private func retirementDeadline(rules: StateRules) -> Date? {
        guard pendingError == nil else { return nil }
        if let removalDeadline { return removalDeadline }
        guard info.state == .idle else { return nil }
        return max(info.stateSince, info.lastEventAt).addingTimeInterval(rules.idleRemoveAfter)
    }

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
        // Child-agent failures never enter the reminder or deduplication state.
        if case .errorObserved(_, let tool) = event.kind, tool?.name == "Subagent" { return false }
        if case .subagentStop(let agentID, _, _) = event.kind {
            guard info.activeSubagents[agentID] != nil else { return false }
            if let key = event.dedupeKey {
                if seenKeys.contains(key) { return false }
                seenKeys.insert(key)
            }
            let before = displayInfo
            info.activeSubagents[agentID] = nil
            return displayInfo != before
        }
        if let key = event.dedupeKey {
            if seenKeys.contains(key) { return false }
            seenKeys.insert(key)
        }
        let before = displayInfo
        if !canApplyModelRequestEvent(event.kind) {
            return displayInfo != before
        }
        if case .errorObserved = event.kind {
            if event.seq != 0 {
                guard event.seq >= lastSeq else { return displayInfo != before }
                lastSeq = event.seq
            }
            if let cwd = event.cwd, !cwd.isEmpty { info.cwd = cwd }
            // Supplemental errors do not refresh activity or offline expiry.
            transition(for: event.kind, rules: rules, now: now)
            return displayInfo != before
        }
        // A supplemental failure may be the first event carrying the project
        // path for an already-known session. Keep project identity current
        // without treating the failure as fresh activity.
        if let cwd = event.cwd, !cwd.isEmpty { info.cwd = cwd }
        if let term = event.terminal { info.terminal = Self.merge(info.terminal, term) }
        info.lastEventAt = now
        record(event, now: now)

        // 乱序：比已生效事件更旧的，只记录不驱动状态。
        if event.seq != 0 {
            if event.seq < lastSeq { return displayInfo != before }
            lastSeq = event.seq
        }
        if case .stop = event.kind, let title = event.title {
            info.title = title
        }
        recordModelRequestEvent(event.kind)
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
        // A live retry may legitimately take longer than the inactivity timeout.
        if info.state.isWorking,
           !(provisionalModelError != nil && info.activeModelRequestID != nil),
           now.timeIntervalSince(info.lastEventAt) >= rules.inactivityTimeout {
            finalizeProvisionalModelError()
            clearTransientActivity()
            set(.idle, now: now)
            return true
        }
        return false
    }

    func nextDeadline(rules: StateRules) -> Date? {
        var next = timer?.at
        if let deadline = retirementDeadline(rules: rules), next == nil || deadline < next! {
            next = deadline
        }
        if info.state.isWorking, !(provisionalModelError != nil && info.activeModelRequestID != nil) {
            let deadline = info.lastEventAt.addingTimeInterval(rules.inactivityTimeout)
            if next == nil || deadline < next! { next = deadline }
        }
        return next
    }

    // MARK: - 转移表（见 docs/M0-architecture.md §6）

    private mutating func transition(for kind: PetEventKind, rules: StateRules, now: Date) {
        let waiting = info.state.isWaiting
        switch kind {
        case .sessionStart:
            finalizedModelFailureInTurn = false
            provisionalModelError = nil
            removalDeadline = nil
            set(.idle, now: now)
        case .promptSubmit:
            finalizedModelFailureInTurn = false
            provisionalModelError = nil
            clearTransientActivity()
            info.waitingText = nil
            set(.thinking, now: now)
        case .modelRequestStart(let requestID, let attempt):
            finalizedModelFailureInTurn = false
            openTools.removeAll()
            info.activeModelRequestID = requestID
            info.activeModelRequestAttempt = attempt
            set(.thinking, now: now)
        case .modelRequestResult(let requestID, let attempt, let status, let error):
            finalizedModelFailureInTurn = false
            if info.activeModelRequestID == requestID, info.activeModelRequestAttempt <= attempt {
                info.activeModelRequestID = nil
                info.activeModelRequestAttempt = 0
            }
            if status == "failed" {
                if !waiting { set(.thinking, now: now) }
                let detail = error.map { "：\($0)" } ?? ""
                let message = "Codex 模型请求第 \(attempt) 次失败\(detail)"
                let sameRequest = provisionalModelError?.modelRequestID == requestID
                if !sameRequest || attempt >= (provisionalModelError?.modelRequestAttempt ?? 0) {
                    provisionalModelError = PendingError(occurredAt: now, message: message, tool: nil,
                                                         modelRequestID: requestID,
                                                         modelRequestAttempt: attempt, source: .mainAgent,
                                                         agentID: nil, agentType: nil)
                }
            } else if ["completed", "cancelled"].contains(status),
                      provisionalModelError?.modelRequestID == requestID,
                      attempt >= (provisionalModelError?.modelRequestAttempt ?? 0) {
                provisionalModelError = nil
            }
        case .subagentStart(let agentID, let agentType):
            info.activeSubagents[agentID] = agentType
            set(.thinking, now: now)
        case .subagentStop(let agentID, _, _):
            info.activeSubagents[agentID] = nil
        case .compactStart(let trigger):
            info.compactingTrigger = trigger
            set(.thinking, now: now)
        case .compactEnd(let trigger):
            if info.compactingTrigger == trigger { info.compactingTrigger = nil }
        case .toolStart(let tool):
            info.compactingTrigger = nil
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
            provisionalModelError = nil
            clearTransientActivity()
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
            finalizeProvisionalModelError()
            clearTransientActivity()
            if finalizedModelFailureInTurn {
                set(.idle, now: now)
            } else {
                if let previous = info.lastCompletedTurnAt, previous >= now {
                    info.lastCompletedTurnAt = previous.addingTimeInterval(0.000_001)
                } else {
                    info.lastCompletedTurnAt = now
                }
                set(.done, now: now, then: (rules.doneHold, .idle))
            }
        case .errorObserved(let message, let tool):
            provisionalModelError = nil
            pendingError = PendingError(occurredAt: now, message: message, tool: tool, modelRequestID: nil,
                                        modelRequestAttempt: 0, source: .mainAgent,
                                        agentID: nil, agentType: nil)
        case .sessionEnd:
            finalizeProvisionalModelError()
            clearTransientActivity()
            set(.offline, now: now)
            removalDeadline = now.addingTimeInterval(rules.offlineRemoveAfter)
        }
    }

    private mutating func finalizeProvisionalModelError() {
        guard let provisionalModelError else { return }
        pendingError = provisionalModelError
        self.provisionalModelError = nil
        finalizedModelFailureInTurn = true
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

    /// Accepts only the newest attempt for each request. Once an attempt has a
    /// PostModelRequest result, a late PreModelRequest or duplicate result for
    /// that attempt cannot make it active again or recreate an acknowledged alert.
    private func canApplyModelRequestEvent(_ kind: PetEventKind) -> Bool {
        let requestID: String
        let attempt: Int
        switch kind {
        case .modelRequestStart(let id, let value):
            requestID = id
            attempt = value
        case .modelRequestResult(let id, let value, _, _):
            requestID = id
            attempt = value
        default:
            return true
        }

        guard attempt > 0 else { return false }
        if let previous = modelRequestProgress[requestID] {
            guard attempt >= previous.attempt else { return false }
            guard attempt != previous.attempt || !previous.isTerminal else { return false }
        }
        return true
    }

    private mutating func recordModelRequestEvent(_ kind: PetEventKind) {
        let requestID: String
        let attempt: Int
        let isTerminal: Bool
        switch kind {
        case .modelRequestStart(let id, let value):
            requestID = id
            attempt = value
            isTerminal = false
        case .modelRequestResult(let id, let value, _, _):
            requestID = id
            attempt = value
            isTerminal = true
        default:
            return
        }

        modelRequestOrder.removeAll { $0 == requestID }
        modelRequestOrder.append(requestID)
        modelRequestProgress[requestID] = ModelRequestProgress(attempt: attempt, isTerminal: isTerminal)
        while modelRequestOrder.count > Self.modelRequestProgressLimit {
            let evicted = modelRequestOrder.removeFirst()
            modelRequestProgress[evicted] = nil
        }
    }

    private mutating func clearTransientActivity() {
        openTools.removeAll()
        info.activeSubagents.removeAll()
        info.compactingTrigger = nil
        info.activeModelRequestID = nil
        info.activeModelRequestAttempt = 0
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
