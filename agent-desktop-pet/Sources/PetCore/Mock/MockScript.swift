import Foundation

/// M1 用的 mock 事件源：把"想看的状态"翻译成一串真实形态的语义事件。
public enum MockScript {
    public static let cwdA = "/Users/demo/projects/agent-desktop-pet"
    public static let cwdB = "/Users/demo/projects/weixin-game"

    public static func events(for state: PetState, session: String = "mock-a", cwd: String = cwdA) -> [PetEvent] {
        let tool = ToolInfo(name: "Bash", summary: "rm -rf .build && swift build", toolUseID: "toolu_\(UUID().uuidString.prefix(8))")
        let kinds: [PetEventKind]
        switch state {
        case .offline: kinds = [.sessionEnd]
        case .idle: kinds = [.sessionStart]
        case .thinking: kinds = [.promptSubmit]
        case .streaming: kinds = [.message(final: false)]
        case .toolRunning:
            kinds = [.toolStart(ToolInfo(name: "Edit", summary: "Sources/PetUI/PetView.swift", toolUseID: "toolu_\(UUID().uuidString.prefix(8))"))]
        case .retrying: kinds = [.retryObserved(message: "Magpie 正在重试接口请求（第 2 次尝试）")]
        case .waitingApproval: kinds = [.toolStart(tool), .permissionRequest(tool)]
        case .waitingInput: kinds = [.askUser("要用 SpriteKit 还是 CAShapeLayer？")]
        case .done: kinds = [.stop]
        case .error:
            kinds = [.errorObserved(message: "swift build 失败：exit 1", tool: tool)]
        }
        let errorKey = state == .error ? "mock-error:\(UUID().uuidString)" : nil
        return kinds.map { kind in
            PetEvent(sessionID: session, kind: kind, cwd: cwd, dedupeKey: errorKey)
        }
    }

    /// 一次工具调用的开始 + 结束（驱动一次敲键盘，不改状态）。
    public static func toolTap(session: String = "mock-a", cwd: String = cwdA) -> [PetEvent] {
        let names = ["Read", "Grep", "Edit", "Bash", "Glob", "WebFetch"]
        let id = "toolu_\(UUID().uuidString.prefix(8))"
        let tool = ToolInfo(name: names.randomElement()!, summary: "Sources/PetCore/StateStore.swift", toolUseID: id)
        return [PetEvent(sessionID: session, kind: .toolStart(tool), cwd: cwd)]
    }

    /// 自动轮播顺序：覆盖 9 个状态与典型转移。
    public static let tour: [PetState] = [
        .idle, .thinking, .streaming, .toolRunning, .waitingApproval, .thinking,
        .waitingInput, .thinking, .streaming, .done, .idle, .error, .thinking, .offline
    ]
}
