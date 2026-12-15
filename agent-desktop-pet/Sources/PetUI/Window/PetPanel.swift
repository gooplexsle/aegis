import AppKit

/// 透明悬浮窗：不激活 App、所有空间可见、全屏 App 上方也可见。
final class PetPanel: NSPanel {
    init(size: CGSize) {
        super.init(contentRect: CGRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isMovable = false // PetView handles dragging so it can distinguish clicks from drags.
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .none
    }

    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
    }

    // 不抢键盘焦点，点击也不会让 App 变成前台。
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 窗口位置记忆与贴边。
enum PanelPlacement {
    private static let key = "ClaudePet.panelOrigin"
    /// 画布四周的透明留白（pt，未缩放）：贴边时允许这部分出屏，让宠物本体贴到屏幕边。
    static let margin = NSEdgeInsets(top: 0, left: 60, bottom: 22, right: 60)
    static let snapDistance: CGFloat = 28

    static func restore(size: CGSize, scale: CGFloat) -> CGPoint {
        if let text = UserDefaults.standard.string(forKey: key) {
            let origin = NSPointFromString(text)
            if let screen = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -size.width / 2, dy: -size.height / 2)
                .contains(CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)) }) {
                return clamp(origin, size: size, scale: scale, in: screen.visibleFrame)
            }
        }
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        return CGPoint(x: visible.maxX - size.width + margin.right * scale - 24,
                       y: visible.minY - margin.bottom * scale + 8)
    }

    static func save(_ origin: CGPoint) {
        UserDefaults.standard.set(NSStringFromPoint(origin), forKey: key)
    }

    /// 拖动结束：离屏幕边缘（以宠物本体计）不足 snapDistance 就贴过去。
    static func snapped(_ origin: CGPoint, size: CGSize, scale: CGFloat, in visible: CGRect) -> CGPoint {
        var out = clamp(origin, size: size, scale: scale, in: visible)
        let left = visible.minX - margin.left * scale
        let right = visible.maxX - size.width + margin.right * scale
        let bottom = visible.minY - margin.bottom * scale
        let top = visible.maxY - size.height
        if abs(out.x - left) < snapDistance { out.x = left }
        if abs(out.x - right) < snapDistance { out.x = right }
        if abs(out.y - bottom) < snapDistance { out.y = bottom }
        if abs(out.y - top) < snapDistance { out.y = top }
        return out
    }

    static func clamp(_ origin: CGPoint, size: CGSize, scale: CGFloat, in visible: CGRect) -> CGPoint {
        let minX = visible.minX - margin.left * scale
        let maxX = visible.maxX - size.width + margin.right * scale
        let minY = visible.minY - margin.bottom * scale
        let maxY = visible.maxY - size.height
        return CGPoint(x: min(max(origin.x, minX), maxX), y: min(max(origin.y, minY), maxY))
    }
}
