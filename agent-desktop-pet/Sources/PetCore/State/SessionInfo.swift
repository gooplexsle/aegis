import Foundation

/// 可调阈值（设置面板会改这些）。
public struct StateRules: Sendable, Equatable {
    /// 工作态无事件超时 → idle（坑 1 兜底）。
    public var inactivityTimeout: TimeInterval = 90
    public var doneHold: TimeInterval = 2.5
    public var streamFinalHold: TimeInterval = 0.4
    public var offlineRemoveAfter: TimeInterval = 5
    /// 回收长期空闲的会话状态；待确认错误和等待用户操作的会话不回收。
    public var idleRemoveAfter: TimeInterval = 30 * 60
    /// 降级切换需要候选状态稳定这么久（防抖）。
    public var settle: TimeInterval = 0.3

    public init() {}
}

public struct SessionInfo: Sendable, Equatable, Identifiable {
    public var id: String
    public var cwd: String?
    /// Codex thread title, when available from the local session index.
    public var title: String? = nil
    public var state: PetState = .idle
    public var stateSince: Date
    public var startedAt: Date
    public var lastEventAt: Date
    /// Last explicit Codex Stop turn end, preserved separately from sticky error display state.
    public var lastCompletedTurnAt: Date?
    /// 当前（或最近一次）工具。
    public var tool: ToolInfo?
    /// 等待态的提示内容：待确认的工具 / 待回答的问题。
    public var waitingText: String?
    /// 当前展示的未确认错误；点击时携带此 ID，避免误清随后出现的新错误。
    public var errorID: UUID?
    /// 是否存在尚未确认的错误，等待态优先展示时也保持为 true。
    public var hasPendingError: Bool = false
    /// 未确认错误的身份和正文，与当前状态展示字段分开保存。
    /// 等待输入 / 审批状态保留 errorID 为 nil 和 waitingText 的既有语义。
    public var pendingErrorID: UUID?
    public var pendingErrorMessage: String?
    public var pendingErrorSource: PetErrorSource = .mainAgent
    public var pendingErrorAgentID: String?
    public var pendingErrorAgentType: String?
    public var pendingErrorOccurredAt: Date?
    public var terminal: TerminalIdentity?
    public var activeSubagents: [String: String] = [:]
    public var compactingTrigger: String?
    public var activeModelRequestID: String?
    public var activeModelRequestAttempt: Int = 0
    public var recent: [String] = []

    public init(id: String, cwd: String?, now: Date) {
        self.id = id
        self.cwd = cwd
        stateSince = now
        startedAt = now
        lastEventAt = now
    }

    /// 项目名：cwd 末段。
    public var project: String {
        if let cwd, !cwd.isEmpty { return (cwd as NSString).lastPathComponent }
        return "未记录项目"
    }
}
