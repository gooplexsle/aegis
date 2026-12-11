import Foundation

/// 宠物总状态。rawValue 即优先级（越大越优先）。
public enum PetState: Int, CaseIterable, Sendable, Codable, Comparable {
    case offline = 0
    case idle
    case done
    case thinking
    case streaming
    case toolRunning
    case retrying
    case error
    case waitingInput
    case waitingApproval

    public static func < (lhs: PetState, rhs: PetState) -> Bool { lhs.rawValue < rhs.rawValue }

    /// 聚合层防抖用的最短停留时间（秒）。
    public var minDwell: TimeInterval {
        switch self {
        case .toolRunning, .retrying: return 0.5
        case .streaming: return 0.4
        case .error: return 1.0
        case .done: return 1.2
        default: return 0.3
        }
    }

    /// 无事件超时兜底只作用于这些"工作中"状态（已知坑 1：Esc 打断不发 Stop）。
    public var isWorking: Bool { self == .thinking || self == .streaming || self == .toolRunning || self == .retrying }

    public var isWaiting: Bool { self == .waitingApproval || self == .waitingInput }

    public var label: String {
        switch self {
        case .offline: return "离线"
        case .idle: return "空闲"
        case .done: return "完成"
        case .thinking: return "思考中"
        case .streaming: return "输出中"
        case .toolRunning: return "执行工具"
        case .retrying: return "正在重试"
        case .error: return "出错"
        case .waitingInput: return "等你输入"
        case .waitingApproval: return "等你确认"
        }
    }
}
