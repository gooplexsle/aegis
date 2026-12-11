import Foundation

/// 工具调用摘要：名字 + 一行人话描述（命令 / 文件 / 模式）。
public struct ToolInfo: Sendable, Equatable, Codable {
    public var name: String
    public var summary: String
    public var toolUseID: String?

    public init(name: String, summary: String = "", toolUseID: String? = nil) {
        self.name = name
        self.summary = summary
        self.toolUseID = toolUseID
    }
}

/// hook 脚本采集的终端身份（已知坑 3）。
public struct TerminalIdentity: Sendable, Equatable, Codable {
    public var termProgram: String?
    public var termSessionID: String?
    public var itermSessionID: String?
    public var tmuxPane: String?
    public var tty: String?
    public var ghosttySurfaceID: String?
    public var pid: Int32?

    public init(termProgram: String? = nil, termSessionID: String? = nil, itermSessionID: String? = nil,
                tmuxPane: String? = nil, tty: String? = nil, ghosttySurfaceID: String? = nil, pid: Int32? = nil) {
        self.termProgram = termProgram
        self.termSessionID = termSessionID
        self.itermSessionID = itermSessionID
        self.tmuxPane = tmuxPane
        self.tty = tty
        self.ghosttySurfaceID = ghosttySurfaceID
        self.pid = pid
    }
}

/// Codex hook 与历史监听器输出的语义事件。
public enum PetEventKind: Sendable, Equatable {
    case sessionStart
    case promptSubmit
    case toolStart(ToolInfo)
    case toolEnd(toolUseID: String?)
    case interrupt
    case permissionRequest(ToolInfo)
    case askUser(String)
    case message(final: Bool)
    case stop
    /// 补充来源晚到的错误：只保留提醒，不改变实时会话状态。
    /// 来源应使用 seq = 0 和稳定的 dedupeKey，避免重扫后重复提醒。
    case errorObserved(message: String?, tool: ToolInfo?)
    /// 外部网关已开始重试：覆盖同一会话中尚未最终确定的单次错误提醒。
    case retryObserved(message: String)
    case sessionEnd

    public var name: String {
        switch self {
        case .sessionStart: return "SessionStart"
        case .promptSubmit: return "UserPromptSubmit"
        case .toolStart(let tool): return "PreToolUse \(tool.name)"
        case .toolEnd: return "PostToolUse"
        case .interrupt: return "Interrupt"
        case .permissionRequest(let tool): return "PermissionRequest \(tool.name)"
        case .askUser: return "AskUser"
        case .message(let final): return final ? "MessageDisplay(final)" : "MessageDisplay"
        case .stop: return "Stop"
        case .errorObserved: return "ErrorObserved"
        case .retryObserved: return "RetryObserved"
        case .sessionEnd: return "SessionEnd"
        }
    }
}

public struct PetEvent: Sendable {
    public var sessionID: String
    /// 单调序号（hook 脚本里的 $EPOCHREALTIME 转纳秒）。0 表示未知，不做乱序判断。
    public var seq: UInt64
    public var kind: PetEventKind
    public var cwd: String?
    public var terminal: TerminalIdentity?
    /// 幂等键；相同键只生效一次。
    public var dedupeKey: String?
    public var receivedAt: Date

    public init(sessionID: String, seq: UInt64 = 0, kind: PetEventKind, cwd: String? = nil,
                terminal: TerminalIdentity? = nil, dedupeKey: String? = nil, receivedAt: Date = Date()) {
        self.sessionID = sessionID
        self.seq = seq
        self.kind = kind
        self.cwd = cwd
        self.terminal = terminal
        self.dedupeKey = dedupeKey
        self.receivedAt = receivedAt
    }
}
