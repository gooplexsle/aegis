import AppKit

/// 宠物内容视图：挂 renderer 的 layer，处理点击 / 拖动，按命中区域切换鼠标穿透。
@MainActor
final class PetView: NSView {
    let renderer: PetRenderer
    var scale: CGFloat = 1 { didSet { applyScale() } }
    var onClick: ((HitTarget) -> Void)?
    var onDragStart: (() -> Void)?
    var onDragEnd: ((CGPoint) -> Void)?
    var onRevealFromEdge: ((Bool) -> Void)?
    var onPointerExit: (() -> Void)?
    var onPointerEnter: (() -> Void)?
    var collapsedEdge: PetScreenEdge? {
        didSet {
            renderer.rootLayer.isHidden = collapsedEdge != nil
            // The expanded canvas may deliberately render beyond its bounds,
            // but the edge handle is a compact standalone avatar.
            layer?.masksToBounds = collapsedEdge != nil
            hud.opacity = collapsedEdge == nil ? 1 : 0
            setAccessibilityRole(collapsedEdge == nil ? .group : .button)
            setAccessibilityLabel(collapsedEdge == nil ? "PetX 桌宠" : "展开 PetX 桌宠")
            setAccessibilityHelp(collapsedEdge == nil ? nil : "悬停或点击展开，也可以拖回桌面。")
            needsDisplay = true
            updateTrackingAreas()
        }
    }
    /// 右键 / control+左键点宠物时弹出的菜单（与菜单栏图标同一份）。
    var contextMenu: NSMenu?
    private let hud = CATextLayer()
    private let edgeAvatarImage: NSImage?
    private var downPoint: CGPoint?
    private var downOrigin: CGPoint = .zero
    private var downHit: HitTarget?
    private var downWasEdgeHandle = false
    private var pointerTracking: NSTrackingArea?
    private(set) var isDragging = false
    static let dragThreshold: CGFloat = 3

    init(renderer: PetRenderer) {
        self.renderer = renderer
        let edgeAvatarURL = Bundle.main.url(forResource: "EdgeAvatar", withExtension: "png")
        edgeAvatarImage = edgeAvatarURL.flatMap { NSImage(contentsOf: $0) }
            ?? NSApp.applicationIconImage
            ?? NSImage(named: NSImage.applicationIconName)
        super.init(frame: CGRect(origin: .zero, size: Canvas.size))
        wantsLayer = true
        autoresizingMask = [.width, .height]
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("PetX 桌宠")
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = false
        layer?.addSublayer(renderer.rootLayer)

        hud.fontSize = 10
        hud.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        hud.foregroundColor = CGColor(gray: 1, alpha: 1)
        hud.backgroundColor = CGColor(gray: 0, alpha: 0.6)
        hud.cornerRadius = 4
        hud.alignmentMode = .left
        hud.isHidden = true
        layer?.addSublayer(hud)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let tracking = NSTrackingArea(rect: bounds,
                                      options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
        pointerTracking = tracking
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        onPointerEnter?()
    }

    override func mouseExited(with event: NSEvent) { onPointerExit?() }

    override func accessibilityPerformPress() -> Bool {
        guard collapsedEdge != nil else { return false }
        onRevealFromEdge?(true)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard collapsedEdge != nil else { return }
        edgeAvatarImage?.draw(in: bounds)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyScale()
    }

    private func applyScale() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.rootLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        renderer.setContentsScale((window?.backingScaleFactor ?? 2) * scale)
        hud.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    /// 切换角色：换掉 renderer 的根 layer，HUD 保持在最上面。
    // MARK: - 调试 HUD

    var hudVisible: Bool {
        get { !hud.isHidden }
        set { hud.isHidden = !newValue }
    }

    func setHUD(_ text: String) {
        guard !hud.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hud.string = text
        let width = bounds.width - 8
        hud.frame = CGRect(x: 4, y: 2, width: width, height: 26)
        CATransaction.commit()
    }

    // MARK: - 坐标

    /// 屏幕坐标 → 画布坐标（未缩放的 260×260）。
    func canvasPoint(fromScreen point: CGPoint) -> CGPoint? {
        guard let window else { return nil }
        let origin = window.frame.origin
        return CGPoint(x: (point.x - origin.x) / scale, y: (point.y - origin.y) / scale)
    }

    /// 每帧调用：鼠标在宠物 / 气泡上时接收事件，否则穿透。
    func updateMousePassThrough(mouse: CGPoint?, forceThrough: Bool) {
        guard let window, !isDragging else { return }
        let hit = mouse.flatMap { renderer.hitTest($0) }
        // The edge tab remains recoverable even when the pet itself is in
        // click-through mode. Its narrow window never covers other controls.
        let ignore = collapsedEdge == nil && (forceThrough || hit == nil)
        if window.ignoresMouseEvents != ignore { window.ignoresMouseEvents = ignore }
    }

    // MARK: - 点击与拖动

    override func rightMouseDown(with event: NSEvent) {
        showContextMenu(event)
    }

    private func showContextMenu(_ event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard let menu = contextMenu,
              collapsedEdge != nil || renderer.hitTest(CGPoint(x: local.x / scale, y: local.y / scale)) != nil else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func mouseDown(with event: NSEvent) {
        downPoint = nil
        downHit = nil
        isDragging = false
        if event.modifierFlags.contains(.control) { showContextMenu(event); return }
        downWasEdgeHandle = collapsedEdge != nil
        if downWasEdgeHandle { onRevealFromEdge?(false) }
        downPoint = NSEvent.mouseLocation
        downOrigin = window?.frame.origin ?? .zero
        let local = convert(event.locationInWindow, from: nil)
        downHit = renderer.hitTest(CGPoint(x: local.x / scale, y: local.y / scale))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let downPoint, let window else { return }
        let now = NSEvent.mouseLocation
        let dx = now.x - downPoint.x, dy = now.y - downPoint.y
        if !isDragging, hypot(dx, dy) < Self.dragThreshold { return }
        if !isDragging {
            isDragging = true
            onDragStart?()
        }
        window.setFrameOrigin(CGPoint(x: downOrigin.x + dx, y: downOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        defer { downPoint = nil; downHit = nil; isDragging = false }
        guard let downPoint else { return }
        // Coalesced events can arrive without mouseDragged before mouseUp.
        let now = NSEvent.mouseLocation
        if !isDragging, hypot(now.x - downPoint.x, now.y - downPoint.y) >= Self.dragThreshold {
            isDragging = true
            onDragStart?()
            window?.setFrameOrigin(CGPoint(x: downOrigin.x + now.x - downPoint.x,
                                           y: downOrigin.y + now.y - downPoint.y))
        }
        if isDragging {
            onDragEnd?(window?.frame.origin ?? .zero)
            return
        }
        guard !event.modifierFlags.contains(.control) else { return }
        if downWasEdgeHandle { onRevealFromEdge?(false); return }
        let local = convert(event.locationInWindow, from: nil)
        let point = CGPoint(x: local.x / scale, y: local.y / scale)
        if let hit = renderer.hitTest(point), hit == downHit { onClick?(hit) }
    }
}
