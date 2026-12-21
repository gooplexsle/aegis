import AppKit
import PetCore

@MainActor
final class SimplePetRenderer: PetRenderer {
    let rootLayer = CALayer()
    private let skin: Skin
    private var avatarHitPath: CGPath?

    var preferredCanvasSize: CGSize { Canvas.size }
    var preferredFPS: Int { 0 }
    var skinName: String { skin.name }
    var debugName: String { "idle" }
    var liveParticles: Int { 0 }
    var waitingBias: TimeInterval = 0

    init(skin: Skin) {
        self.skin = skin
        rootLayer.bounds = CGRect(origin: .zero, size: Canvas.size)
        rootLayer.anchorPoint = .zero
        rootLayer.position = .zero
        rootLayer.masksToBounds = false
        installAvatar()
    }

    func apply(_ snapshot: PetSnapshot) {}

    func update(time: CFTimeInterval, mouse: CGPoint?, screenCenter: CGPoint?) {}

    func hitTest(_ point: CGPoint) -> HitTarget? {
        guard let avatarHitPath,
              avatarHitPath.contains(point, using: .winding, transform: .identity) else { return nil }
        return .pet
    }

    func poke() {}

    func setContentsScale(_ scale: CGFloat) {
        func setScale(_ layer: CALayer) {
            layer.contentsScale = scale
            layer.sublayers?.forEach(setScale)
        }
        setScale(rootLayer)
    }

    func suspend() {}

    private func installAvatar() {
        let frame = Canvas.avatarFrame
        let avatar = ChatGPTAvatar.makeLayer()
        avatar.frame = frame
        avatarHitPath = ChatGPTAvatar.hitPath(in: frame)
        rootLayer.addSublayer(avatar)
    }
}
