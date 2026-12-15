import AppKit
import PetCore
import QuartzCore

/// 头顶气泡：标题最多两行 + 一行项目名。弹簧弹出 / 收起，内容变化时重新排版。
@MainActor
final class BubbleLayer {
    enum Style: Equatable { case normal, approval, urgent, soft }

    struct Content: Equatable {
        var title: String
        var subtitle: String?
        var style: Style
    }

    let root = CALayer()
    private let background = CAShapeLayer()
    private let title = CATextLayer()
    private let subtitle = CATextLayer()
    private var spring = Spring(0, stiffness: 320, dampingRatio: 0.55)
    private var target: CGFloat = 0
    private(set) var content: Content?
    private let palette: Skin.Palette
    private var size = CGSize.zero
    /// 气泡底部尖角指向的位置（画布坐标）。
    static let anchor = CGPoint(x: 130, y: 190)
    static let maxWidth: CGFloat = 236
    private static let canvasInset: CGFloat = 5
    static let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    static let projectFont = NSFont.systemFont(ofSize: 15.5, weight: .semibold)

    init(skin: Skin) {
        palette = skin.palette
        root.anchorPoint = CGPoint(x: 0.5, y: 0)
        root.position = Self.anchor
        root.isHidden = true
        background.fillColor = palette.bubble.cgColor()
        background.lineWidth = 1.5
        background.shadowColor = CGColor(gray: 0, alpha: 1)
        background.shadowOpacity = 0.12
        background.shadowRadius = 3
        background.shadowOffset = CGSize(width: 0, height: -1)
        for layer in [title, subtitle] {
            layer.truncationMode = .end
            layer.alignmentMode = .center
            layer.contentsScale = 2
        }
        title.isWrapped = true
        subtitle.isWrapped = false
        title.font = Self.titleFont
        title.fontSize = Self.titleFont.pointSize
        title.foregroundColor = palette.bubbleText.cgColor()
        subtitle.font = Self.projectFont
        subtitle.fontSize = Self.projectFont.pointSize
        subtitle.foregroundColor = palette.bubbleText.cgColor()
        [background, title, subtitle].forEach(root.addSublayer)
    }

    var isSettling: Bool { abs(spring.value - target) > 0.005 || abs(spring.velocity) > 0.01 }

    var isVisible: Bool { !root.isHidden && spring.value > 0.2 }

    /// 气泡在画布坐标中的矩形（用于点击检测）。
    var frame: CGRect? {
        guard isVisible else { return nil }
        return root.frame
    }

    func show(_ next: Content) {
        target = 1
        guard next != content else { return }
        let textChanged = content?.title != next.title || content?.subtitle != next.subtitle
        content = next
        if textChanged {
            layout(next)
        }
        // 内容换了：轻微回缩再弹出，提示"有新东西"。
        if textChanged && spring.value > 0.5 { spring.velocity = -3 }
        background.strokeColor = strokeColor(next.style)
    }

    func hide() { target = 0 }

    func showImmediately(_ next: Content) {
        target = 1
        let textChanged = content?.title != next.title || content?.subtitle != next.subtitle
        content = next
        if textChanged { layout(next) }
        spring.value = 1
        spring.velocity = 0
        root.isHidden = false
        root.opacity = 1
        background.strokeColor = strokeColor(next.style)
        applyPresentationScale(1)
    }

    func hideImmediately() {
        target = 0
        spring.value = 0
        spring.velocity = 0
        root.opacity = 0
        root.isHidden = true
        content = nil
    }

    func setContentsScale(_ scale: CGFloat) {
        [root, background, title, subtitle].forEach { $0.contentsScale = scale }
    }

    func update(dt: CGFloat) {
        spring.step(to: target, dt: dt)
        let value = max(spring.value, 0)
        root.isHidden = target == 0 && value < 0.02
        guard !root.isHidden else {
            if target == 0 { content = nil }
            return
        }
        root.opacity = Float(clamp01(value * 1.6))
        applyPresentationScale(value)
    }

    private func applyPresentationScale(_ value: CGFloat) {
        // 两行标题也保留完整项目名行，并为描边和阴影留出画布边距。
        // 弹簧过冲时同样限制边界，点击区域由实际 frame 跟随。
        let maxScale = (Canvas.size.width - Self.canvasInset * 2) / max(size.width, 1)
        let scale = min(value, maxScale)
        root.position = CGPoint(x: Self.anchor.x,
                                y: min(Self.anchor.y, Canvas.size.height - Self.canvasInset - size.height * scale))
        root.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
    }

    private func strokeColor(_ style: Style) -> CGColor {
        switch style {
        case .approval: return palette.outlineWaitEnd.cgColor()
        case .urgent: return palette.outlineUrgent.cgColor()
        case .soft: return palette.line.cgColor(alpha: 0.25)
        case .normal: return palette.line.cgColor(alpha: 0.45)
        }
    }

    private func layout(_ content: Content) {
        let padX: CGFloat = 10, padY: CGFloat = 7
        let tail: CGFloat = 7, gap: CGFloat = 3
        let textWidth = Self.maxWidth - padX * 2
        let titleSize = Self.measure(content.title, font: Self.titleFont, width: textWidth, lines: 2)
        let subSize = content.subtitle.map { Self.measure($0, font: Self.projectFont, width: textWidth, lines: 1) } ?? .zero
        let innerWidth = max(titleSize.width, subSize.width, 40)
        let width = ceil(innerWidth + padX * 2)
        let height = ceil(titleSize.height + (content.subtitle == nil ? 0 : subSize.height + gap) + padY * 2)
        size = CGSize(width: width, height: height + tail)
        root.bounds = CGRect(origin: .zero, size: size)
        applyPresentationScale(max(spring.value, 0))

        let box = CGRect(x: 0, y: tail, width: width, height: height)
        let path = CGMutablePath(roundedRect: box, cornerWidth: 10, cornerHeight: 10, transform: nil)
        let tailPath = CGMutablePath()
        tailPath.move(to: CGPoint(x: width / 2 - 7, y: tail + 0.5))
        tailPath.addLine(to: CGPoint(x: width / 2, y: 0))
        tailPath.addLine(to: CGPoint(x: width / 2 + 7, y: tail + 0.5))
        tailPath.closeSubpath()
        path.addPath(tailPath)
        background.path = path

        title.string = content.title
        title.frame = CGRect(x: padX, y: box.maxY - padY - titleSize.height, width: innerWidth, height: titleSize.height)
        subtitle.isHidden = content.subtitle == nil
        subtitle.string = content.subtitle
        subtitle.frame = CGRect(x: padX, y: box.minY + padY - 1, width: innerWidth, height: subSize.height + 1)
    }

    static func measure(_ text: String, font: NSFont, width: CGFloat, lines: Int) -> CGSize {
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        if lines == 1 {
            return CGSize(width: min(ceil(attributed.size().width) + 2, width), height: lineHeight + 1)
        }
        let rect = attributed.boundingRect(with: CGSize(width: width, height: 400),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: min(ceil(rect.width) + 2, width), height: min(ceil(rect.height), lineHeight * CGFloat(lines)) + 1)
    }
}

extension BubbleLayer {
    /// 各状态的气泡文案（矢量 / 像素渲染器共用）。
    static func makeContent(for visual: VisualState, snapshot: PetSnapshot) -> Content? {
        let primary = snapshot.primary
        let waitingText = primary?.waitingText
        var subtitle = primary.map { "项目 \($0.project)" }
        if let primary, !primary.activeSubagents.isEmpty {
            subtitle = (subtitle ?? "") + " · \(primary.activeSubagents.count) 个子代理"
        }
        let othersWaiting = snapshot.sessions.filter { $0.state.isWaiting && $0.id != primary?.id }.count
        if othersWaiting > 0 { subtitle = (subtitle ?? "") + " · 另有 \(othersWaiting) 个会话在等" }
        switch visual {
        case .thinking:
            if let trigger = primary?.compactingTrigger {
                return .init(title: "正在压缩上下文（\(trigger)）", subtitle: subtitle, style: .normal)
            }
            if let primary, primary.activeModelRequestAttempt > 1 {
                return .init(title: "正在重试模型请求（第 \(primary.activeModelRequestAttempt) 次）",
                             subtitle: subtitle, style: .normal)
            }
            if let primary, !primary.activeSubagents.isEmpty {
                return .init(title: "正在运行 \(primary.activeSubagents.count) 个子代理",
                             subtitle: subtitle, style: .normal)
            }
            return nil
        case .approval(let level):
            return .init(title: "等你确认：\(waitingText ?? "工具调用")", subtitle: subtitle,
                         style: level == 1 ? .urgent : .approval)
        case .waitingInput:
            let text = waitingText.map { "等你回答：\($0)" } ?? "等你输入"
            return .init(title: text, subtitle: subtitle, style: .approval)
        case .error:
            return .init(title: waitingText.map { "出错了：\($0)" } ?? "出错了", subtitle: subtitle, style: .normal)
        case .done:
            return .init(title: waitingText ?? "搞定啦", subtitle: subtitle, style: .soft)
        default:
            return nil
        }
    }
}
