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
        let isModelRequest: Bool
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
        if info.state.isWorking, now.timeIntervalSince(info.lastEventAt) >= rules.inactivityTimeout {
            clearTransientActivity()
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
            clearTransientActivity()
            info.waitingText = nil
            set(.thinking, now: now)
        case .modelRequestStart(let requestID, let attempt):
            openTools.removeAll()
            info.activeModelRequestID = requestID
            info.activeModelRequestAttempt = attempt
            if pendingError?.isModelRequest == true,
               pendingError?.modelRequestID == requestID,
               attempt > (pendingError?.modelRequestAttempt ?? 0) {
                pendingError = nil
            }
            set(.thinking, now: now)
        case .modelRequestResult(let requestID, let attempt, let status, let error):
            if info.activeModelRequestID == requestID, info.activeModelRequestAttempt <= attempt {
                info.activeModelRequestID = nil
                info.activeModelRequestAttempt = 0
            }
            if status == "failed" {
                let detail = error.map { "：\($0)" } ?? ""
                let message = "Codex 模型请求第 \(attempt) 次失败\(detail)"
                let sameRequest = pendingError?.isModelRequest == true && pendingError?.modelRequestID == requestID
                if !sameRequest || attempt >= (pendingError?.modelRequestAttempt ?? 0) {
                    pendingError = PendingError(occurredAt: now, message: message, tool: nil,
                                                modelRequestID: requestID, isModelRequest: true,
                                                modelRequestAttempt: attempt, source: .mainAgent,
                                                agentID: nil, agentType: nil)
                }
            } else if pendingError?.isModelRequest == true,
                      pendingError?.modelRequestID == requestID,
                      attempt >= (pendingError?.modelRequestAttempt ?? 0) {
                pendingError = nil
            }
        case .subagentStart(let agentID, let agentType):
            info.activeSubagents[agentID] = agentType
            set(.thinking, now: now)
        case .subagentStop(let agentID, let agentType, let failure):
            info.activeSubagents[agentID] = nil
            if let failure {
                pendingError = PendingError(occurredAt: now, message: failure,
                                            tool: ToolInfo(name: "Subagent", toolUseID: agentID),
                                            modelRequestID: nil, isModelRequest: false, modelRequestAttempt: 0,
                                            source: .subagent, agentID: agentID, agentType: agentType)
            }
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
            clearTransientActivity()
            set(.done, now: now, then: (rules.doneHold, .idle))
        case .errorObserved(let message, let tool):
            let isSubagent = tool?.name == "Subagent"
            let source: PetErrorSource = isSubagent ? .subagent : .mainAgent
            pendingError = PendingError(occurredAt: now, message: message, tool: tool, modelRequestID: nil,
                                        isModelRequest: false, modelRequestAttempt: 0, source: source,
                                        agentID: isSubagent ? tool?.toolUseID : nil,
                                        agentType: nil)
        case .sessionEnd:
            clearTransientActivity()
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
