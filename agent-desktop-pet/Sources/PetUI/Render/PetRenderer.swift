import AppKit
import PetCore

/// 渲染后端接口。
@MainActor
protocol PetRenderer: AnyObject {
    /// 挂在宠物窗口内容视图上的根 layer（逻辑尺寸 260×260 pt）。
    var rootLayer: CALayer { get }
    /// 根据 renderer 内容调整画布尺寸。
    var preferredCanvasSize: CGSize { get }
    /// 新快照到来（状态、session、工具脉冲）。
    func apply(_ snapshot: PetSnapshot)
    /// 每帧推进。`time` 为单调时间（秒），`mouse` 为鼠标在画布坐标系中的位置。
    func update(time: CFTimeInterval, mouse: CGPoint?, screenCenter: CGPoint?)
    /// 画布坐标系中可点击的区域（其余区域鼠标穿透）。
    func hitTest(_ point: CGPoint) -> HitTarget?
    /// 点了宠物本体的小反应。
    func poke()
    func setContentsScale(_ scale: CGFloat)
    func setAppearance(_ appearance: NSAppearance)
    /// 窗口不可见时释放粒子。
    func suspend()
    /// 当前状态推荐的帧率。
    var preferredFPS: Int { get }
    var skinName: String { get }
    /// 调试名（HUD / 设置窗口），如 "approval(1)"。
    var debugName: String { get }
    /// 调试用：把"已等待时长"往前推。
    var waitingBias: TimeInterval { get set }
    /// 存活的粒子发射器个数（HUD）。
    var liveParticles: Int { get }
}

extension PetRenderer {
    func setAppearance(_ appearance: NSAppearance) {}
    var preferredCanvasSize: CGSize { Canvas.size }
}

enum RendererFactory {
    @MainActor
    static func make() -> PetRenderer { SimplePetRenderer(skin: .coder) }
}

enum HitTarget: Equatable {
    case pet
}

/// 逻辑画布尺寸。
enum Canvas {
    static let size = CGSize(width: 260, height: 260)
    /// The avatar stays 44 pt in every presentation on a transparent canvas.
    static let avatarFrame = CGRect(x: 108, y: 88, width: 44, height: 44)
}

extension SessionInfo {
    var shortIdentity: String {
        let rawID = id.hasPrefix("codex:") ? String(id.dropFirst("codex:".count)) : id
        return "Codex · \(rawID.prefix(8))"
    }
}
