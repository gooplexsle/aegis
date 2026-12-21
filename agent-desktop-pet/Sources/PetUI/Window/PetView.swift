import AppKit

/// Hosts the compact ChatGPT avatar on a transparent canvas.
@MainActor
final class PetView: NSView {
    let renderer: PetRenderer
    var scale: CGFloat = 1 { didSet { applyScale() } }
    var onClick: ((HitTarget) -> Void)?
    var onDragStart: (() -> Void)?
    var onDragEnd: ((CGPoint) -> Void)?
    var onPointerEnter: (() -> Void)?
    var onPointerExit: (() -> Void)?
    var onRevealFromEdge: ((Bool) -> Void)?
    var contextMenu: NSMenu?

    var collapsedEdge: PetScreenEdge? {
        didSet {
            let collapsed = collapsedEdge != nil
            renderer.rootLayer.isHidden = collapsed
            layer?.masksToBounds = collapsed
            edgeAvatar.isHidden = !collapsed
            setAccessibilityRole(.button)
            setAccessibilityLabel("ChatGPT 图标")
            setAccessibilityHelp("点击查看消息记录，可拖动调整位置。")
            updateAvatarFrame()
            needsDisplay = true
            updateTrackingAreas()
        }
    }

    private let edgeAvatar = ChatGPTAvatar.makeLayer()
    private var edgeAvatarHitPath: CGPath?
    private var cachedEdgeAvatarFrame: CGRect?
    private var cachedEdgeAvatarScale: CGFloat?
    private var cachedRendererContentsScale: CGFloat?
    private var lastAppearanceName: NSAppearance.Name?
    private var downPoint: CGPoint?
    private var downOrigin: CGPoint = .zero
    private var downHit: HitTarget?
    private var downWasHandle = false
    private var pointerTracking: NSTrackingArea?
    private(set) var isDragging = false
    private(set) var isContextMenuOpen = false
    static let dragThreshold: CGFloat = 3

    init(renderer: PetRenderer) {
        self.renderer = renderer
        super.init(frame: CGRect(origin: .zero, size: Canvas.size))
        wantsLayer = true
        autoresizingMask = [.width, .height]
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("ChatGPT 图标")
        setAccessibilityHelp("点击查看消息记录，可拖动调整位置。")
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = false
        layer?.addSublayer(renderer.rootLayer)
        layer?.addSublayer(edgeAvatar)
        edgeAvatar.isHidden = true
        synchronizeEffectiveAppearance()
        updateAvatarFrame()
        collapsedEdge = nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyScale()
        updateAvatarFrame()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        synchronizeEffectiveAppearance()
    }

    override func layout() {
        super.layout()
        updateAvatarFrame()
    }

    override func updateTrackingAreas() {
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let tracking = NSTrackingArea(rect: bounds,
                                     options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                     owner: self, userInfo: nil)
        addTrackingArea(tracking)
        pointerTracking = tracking
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { onPointerEnter?() }

    override func mouseExited(with event: NSEvent) { onPointerExit?() }

    override func accessibilityPerformPress() -> Bool {
        // The click handler can open history directly from the edge handle.
        // Keeping the 44pt panel in place avoids shifting the avatar on click.
        onClick?(.pet)
        return true
    }

    private func applyScale() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.rootLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        let contentsScale = (window?.backingScaleFactor ?? 2) * scale
        if cachedRendererContentsScale != contentsScale {
            cachedRendererContentsScale = contentsScale
            renderer.setContentsScale(contentsScale)
        }
        CATransaction.commit()
    }

    private var edgeAvatarFrame: CGRect {
        let size = ChatGPTAvatar.size
        return CGRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2,
                      width: size, height: size)
    }

    private func updateAvatarFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let frame = edgeAvatarFrame
        if cachedEdgeAvatarFrame != frame {
            cachedEdgeAvatarFrame = frame
            edgeAvatar.frame = frame
            edgeAvatarHitPath = ChatGPTAvatar.hitPath(in: frame)
        }
        let contentsScale = window?.backingScaleFactor ?? 2
        if cachedEdgeAvatarScale != contentsScale {
            cachedEdgeAvatarScale = contentsScale
            func updateScale(of layer: CALayer) {
                layer.contentsScale = contentsScale
                layer.sublayers?.forEach(updateScale(of:))
            }
            updateScale(of: edgeAvatar)
        }
        CATransaction.commit()
    }

    private func synchronizeEffectiveAppearance() {
        let effective = effectiveAppearance
        let name = effective.bestMatch(from: [.aqua, .darkAqua]) ?? effective.name
        guard name != lastAppearanceName else { return }
        lastAppearanceName = name
        renderer.setAppearance(effective)
    }

    /// Screen coordinates to the renderer's logical canvas (260×260 pt before reminders extend it).
    func canvasPoint(fromScreen point: CGPoint) -> CGPoint? {
        guard let window else { return nil }
        let windowPoint = window.convertPoint(fromScreen: point)
        let localPoint = convert(windowPoint, from: nil)
        return CGPoint(x: localPoint.x / scale, y: localPoint.y / scale)
    }

    func interactionTarget(at point: CGPoint) -> HitTarget? {
        if collapsedEdge != nil {
            let localPoint = CGPoint(x: point.x * scale, y: point.y * scale)
            guard edgeAvatarHitPath?.contains(localPoint, using: .winding, transform: .identity) == true else {
                return nil
            }
            return .pet
        }
        return renderer.hitTest(point)
    }

    /// Transparent panel stays click-through outside the avatar.
    func updateMousePassThrough(mouse: CGPoint?) {
        guard let window, downPoint == nil else { return }
        let shouldIgnore = mouse.flatMap { interactionTarget(at: $0) } == nil
        if window.ignoresMouseEvents != shouldIgnore { window.ignoresMouseEvents = shouldIgnore }
    }

    override func rightMouseDown(with event: NSEvent) { showContextMenu(event) }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            showContextMenu(event)
            return
        }
        let point = canvasPoint(for: event)
        downHit = interactionTarget(at: point)
        downWasHandle = collapsedEdge != nil && downHit == .pet
        downPoint = NSEvent.mouseLocation
        downOrigin = window?.frame.origin ?? .zero
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard downHit == .pet, let downPoint, let window else { return }
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - downPoint.x
        let dy = mouse.y - downPoint.y
        if !isDragging, hypot(dx, dy) < Self.dragThreshold { return }
        if !isDragging {
            if downWasHandle {
                // Keep the full size avatar centered under the pointer as it expands.
                onRevealFromEdge?(false)
                downOrigin = CGPoint(x: downPoint.x - Canvas.avatarFrame.midX,
                                     y: downPoint.y - Canvas.avatarFrame.midY)
            }
            isDragging = true
            onDragStart?()
        }
        window.setFrameOrigin(CGPoint(x: downOrigin.x + dx, y: downOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            downPoint = nil
            downHit = nil
            downWasHandle = false
            isDragging = false
        }
        guard let downPoint else { return }
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - downPoint.x
        let dy = mouse.y - downPoint.y
        // macOS may coalesce a short drag into the final mouse-up event.
        if !isDragging, downHit == .pet, hypot(dx, dy) >= Self.dragThreshold {
            if downWasHandle {
                onRevealFromEdge?(false)
                downOrigin = CGPoint(x: downPoint.x - Canvas.avatarFrame.midX,
                                     y: downPoint.y - Canvas.avatarFrame.midY)
            }
            isDragging = true
            onDragStart?()
            window?.setFrameOrigin(CGPoint(x: downOrigin.x + dx, y: downOrigin.y + dy))
        }
        if isDragging {
            onDragEnd?(window?.frame.origin ?? .zero)
            return
        }
        if downWasHandle, downHit == .pet {
            // The edge handle is already the clickable avatar. Let AppController
            // open its history panel without first expanding the large canvas.
            onClick?(.pet)
            return
        }
        let point = canvasPoint(for: event)
        if let downHit, interactionTarget(at: point) == downHit { onClick?(downHit) }
    }

    private func canvasPoint(for event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(x: local.x / scale, y: local.y / scale)
    }

    private func showContextMenu(_ event: NSEvent) {
        guard let contextMenu,
              interactionTarget(at: canvasPoint(for: event)) != nil else { return }
        isContextMenuOpen = true
        onPointerEnter?()
        defer {
            isContextMenuOpen = false
            onPointerExit?()
        }
        NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
    }
}
