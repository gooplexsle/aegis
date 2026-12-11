import Foundation
import PetCore

/// 视觉状态：PetState 再细分出等待确认的三档紧迫度。
enum VisualState: Equatable {
    case offline, idle, thinking, streaming, toolRunning
    case approval(level: Int) // 0 正常 / 1 着急(30s) / 2 举牌打盹(2min)
    case waitingInput, done, error

    static func from(_ state: PetState, waitingFor seconds: TimeInterval) -> VisualState {
        switch state {
        case .offline: return .offline
        case .idle: return .idle
        case .thinking: return .thinking
        case .streaming: return .streaming
        case .toolRunning: return .toolRunning
        case .retrying: return .thinking
        case .waitingApproval: return .approval(level: seconds >= 120 ? 2 : (seconds >= 30 ? 1 : 0))
        case .waitingInput: return .waitingInput
        case .done: return .done
        case .error: return .error
        }
    }

    /// 帧率策略：静态程度高的状态用 30fps，其余 60fps。
    var fps: Int {
        switch self {
        case .offline, .idle, .approval(level: 2): return 30
        default: return 60
        }
    }
}
