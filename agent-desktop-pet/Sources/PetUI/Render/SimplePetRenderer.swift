import AppKit
import PetCore

/// A compact ChatGPT avatar with one clickable pending-error bubble.
@MainActor
final class SimplePetRenderer: PetRenderer {
    let rootLayer = CALayer()
    private let skin: Skin
    private let bubble = CAShapeLayer()
    private let bubbleProject = CATextLayer()
    private let bubbleAgent = CATextLayer()
    private let bubbleMessage = CATextLayer()
    private var bubbleFrame = CGRect.zero
    private var avatarHitPath: CGPath?
    private var pendingError: SessionInfo?
    private var completionNotice: SessionInfo?
    private var lastBubbleText: NotificationText?
    var waitingBias: TimeInterval = 0

    var preferredFPS: Int { 12 }
    var skinName: String { skin.name }
    var debugName: String {
        if pendingError != nil { return "pending-error" }
        return completionNotice == nil ? "idle" : "completion-notice"
    }
    var liveParticles: Int { 0 }

    struct NotificationText: Equatable {
        let project: String
        let agent: String
        let message: String
        let isCompletion: Bool
    }

    init(skin: Skin) {
        self.skin = skin
        rootLayer.bounds = CGRect(origin: .zero, size: Canvas.size)
        rootLayer.anchorPoint = .zero
        rootLayer.position = .zero
        rootLayer.masksToBounds = false
        installAvatar()
        installBubble()
    }

    func apply(_ snapshot: PetSnapshot) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let nextError = snapshot.primary.flatMap { $0.hasPendingError ? $0 : nil }
            ?? snapshot.sessions.last(where: \.hasPendingError)
        let nextCompletion = nextError == nil && snapshot.state == .done ? snapshot.primary : nil
        pendingError = nextError
        completionNotice = nextCompletion
        guard let next = nextError ?? nextCompletion else {
            bubble.isHidden = true
            bubbleProject.isHidden = true
            bubbleAgent.isHidden = true
            bubbleMessage.isHidden = true
            lastBubbleText = nil
            return
        }

        let text = nextError == nil ? Self.completionNotificationText(for: next) : Self.notificationText(for: next)
        if lastBubbleText != text {
            bubbleProject.string = text.project
            bubbleAgent.string = text.agent
            bubbleMessage.string = text.message
            lastBubbleText = text
            bubble.strokeColor = (text.isCompletion ? skin.palette.outlineWait : skin.palette.outlineError).cgColor()
        }
        bubble.isHidden = false
        bubbleProject.isHidden = false
        bubbleAgent.isHidden = false
        bubbleMessage.isHidden = false
    }

    static func notificationText(for session: SessionInfo) -> NotificationText {
        let agent: String
        switch session.pendingErrorSource {
        case .mainAgent:
            agent = "主代理"
        case .subagent:
            let type = (session.pendingErrorAgentType ?? "").split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            agent = type.isEmpty ? "子代理" : "子代理·\(type)"
        }

        let normalizedMessage = (session.pendingErrorMessage ?? "发生错误")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let message = normalizedMessage.isEmpty ? "发生错误" : normalizedMessage
        let preview = message.count > 120 ? String(message.prefix(120)) + "…" : message
        return NotificationText(project: session.project, agent: agent, message: preview, isCompletion: false)
    }

    static func completionNotificationText(for session: SessionInfo) -> NotificationText {
        NotificationText(project: session.project, agent: "任务完成", message: "点击查看并收起",
                         isCompletion: true)
    }

    func update(time: CFTimeInterval, mouse: CGPoint?, screenCenter: CGPoint?) {}

    func hitTest(_ point: CGPoint) -> HitTarget? {
        if (pendingError != nil || completionNotice != nil), let path = bubble.path {
            let bubblePoint = CGPoint(x: point.x - bubbleFrame.minX, y: point.y - bubbleFrame.minY)
            if path.contains(bubblePoint, using: .winding, transform: .identity) { return .bubble }
        }
        if let avatarHitPath, avatarHitPath.contains(point, using: .winding, transform: .identity) {
            return .pet
        }
        return nil
    }

    func poke() {}

    func setContentsScale(_ scale: CGFloat) {
        func applyScale(to layer: CALayer) {
            layer.contentsScale = scale
            layer.sublayers?.forEach(applyScale(to:))
        }
        applyScale(to: rootLayer)
    }

    func suspend() {}

    private func installAvatar() {
        let frame = Canvas.avatarFrame
        let avatar = ChatGPTAvatar.makeLayer()
        avatar.frame = frame
        avatarHitPath = ChatGPTAvatar.hitPath(in: frame)
        rootLayer.addSublayer(avatar)
    }

    private func installBubble() {
        // Keep the fixed bubble above the 44pt avatar and inside the 260pt canvas.
        bubbleFrame = CGRect(x: 8, y: 132, width: 244, height: 84)
        bubble.frame = bubbleFrame
        bubble.fillColor = skin.palette.bubble.cgColor()
        bubble.strokeColor = skin.palette.outlineError.cgColor()
        bubble.lineWidth = 1.5
        bubble.shadowColor = CGColor(gray: 0, alpha: 1)
        bubble.shadowOpacity = 0.14
        bubble.shadowRadius = 3
        bubble.shadowOffset = CGSize(width: 0, height: -1)
        let path = CGMutablePath(roundedRect: CGRect(x: 0, y: 8, width: 244, height: 74),
                                 cornerWidth: 12, cornerHeight: 12, transform: nil)
        path.move(to: CGPoint(x: 110, y: 9))
        path.addLine(to: CGPoint(x: 122, y: 0))
        path.addLine(to: CGPoint(x: 134, y: 9))
        path.closeSubpath()
        bubble.path = path
        bubble.isHidden = true
        rootLayer.addSublayer(bubble)

        bubbleProject.frame = CGRect(x: 12, y: 48, width: 220, height: 31)
        bubbleProject.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        bubbleProject.fontSize = 12.5
        bubbleProject.foregroundColor = skin.palette.bubbleText.cgColor()
        bubbleProject.alignmentMode = .center
        bubbleProject.isWrapped = true
        bubbleProject.truncationMode = .end

        bubbleAgent.frame = CGRect(x: 12, y: 32, width: 220, height: 15)
        bubbleAgent.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        bubbleAgent.fontSize = 10.5
        bubbleAgent.foregroundColor = skin.palette.bubbleText.cgColor()
        bubbleAgent.alignmentMode = .center
        bubbleAgent.isWrapped = false
        bubbleAgent.truncationMode = .end

        bubbleMessage.frame = CGRect(x: 12, y: 15, width: 220, height: 15)
        bubbleMessage.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        bubbleMessage.fontSize = 10.5
        bubbleMessage.foregroundColor = skin.palette.bubbleText.cgColor()
        bubbleMessage.alignmentMode = .center
        bubbleMessage.isWrapped = false
        bubbleMessage.truncationMode = .end

        [bubbleProject, bubbleAgent, bubbleMessage].forEach {
            $0.isHidden = true
            bubble.addSublayer($0)
        }
    }
}
