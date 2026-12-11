import Foundation

enum PetScreenEdge: CaseIterable, Equatable {
    case left, right, bottom, top
}

/// Geometry stays independent of NSScreen so disconnected displays and negative
/// screen coordinates can be tested without changing the desktop configuration.
struct PetEdgeScreen: Equatable {
    var id: String
    var visibleFrame: CGRect
}

struct PetEdgeDock: Equatable {
    var screenID: String
    var edge: PetScreenEdge
    var expandedFrame: CGRect
}

enum PetEdgeGeometry {
    static let snapDistance: CGFloat = 28
    static let handleSize: CGFloat = 44

    static func screen(for frame: CGRect, among screens: [PetEdgeScreen]) -> PetEdgeScreen? {
        screens.max { lhs, rhs in
            let leftArea = intersectionArea(frame, lhs.visibleFrame)
            let rightArea = intersectionArea(frame, rhs.visibleFrame)
            if leftArea != rightArea { return leftArea < rightArea }
            return distanceSquared(frame.center, to: lhs.visibleFrame) > distanceSquared(frame.center, to: rhs.visibleFrame)
        }
    }

    /// Preserve the existing canvas margins used for dragging and placement.
    /// At corners only the closest edge wins, leaving a single recoverable tab.
    static func dock(for frame: CGRect, scale: CGFloat, in screen: PetEdgeScreen) -> PetEdgeDock? {
        let visible = screen.visibleFrame
        let limits = expandedLimits(size: frame.size, scale: scale, in: visible)
        let clampedOrigin = clamped(frame.origin, size: frame.size, scale: scale, in: visible)
        let distances: [(PetScreenEdge, CGFloat)] = [
            (.left, abs(clampedOrigin.x - limits.minX)),
            (.right, abs(clampedOrigin.x - limits.maxX)),
            (.bottom, abs(clampedOrigin.y - limits.minY)),
            (.top, abs(clampedOrigin.y - limits.maxY))
        ]
        guard let nearest = distances.min(by: { $0.1 < $1.1 }), nearest.1 <= snapDistance else { return nil }
        var origin = clampedOrigin
        switch nearest.0 {
        case .left: origin.x = limits.minX
        case .right: origin.x = limits.maxX
        case .bottom: origin.y = limits.minY
        case .top: origin.y = limits.maxY
        }
        return PetEdgeDock(screenID: screen.id, edge: nearest.0,
                           expandedFrame: CGRect(origin: origin, size: frame.size))
    }

    /// Restore a saved dock only when its expanded origin is already exactly
    /// on a dock edge. Nearby default placements must remain ordinary windows.
    static func restoredDock(for frame: CGRect, scale: CGFloat,
                             among screens: [PetEdgeScreen]) -> PetEdgeDock? {
        guard let screen = screen(for: frame, among: screens),
              let candidate = dock(for: frame, scale: scale, in: screen),
              abs(frame.origin.x - candidate.expandedFrame.origin.x) <= 0.5,
              abs(frame.origin.y - candidate.expandedFrame.origin.y) <= 0.5 else {
            return nil
        }
        return candidate
    }

    static func relocated(_ dock: PetEdgeDock, size: CGSize, scale: CGFloat,
                          among screens: [PetEdgeScreen]) -> PetEdgeDock? {
        guard let screen = screens.first(where: { $0.id == dock.screenID }) ?? screen(for: dock.expandedFrame, among: screens) else { return nil }
        var frame = CGRect(origin: dock.expandedFrame.origin, size: size)
        let limits = expandedLimits(size: size, scale: scale, in: screen.visibleFrame)
        frame.origin = clamped(frame.origin, size: size, scale: scale, in: screen.visibleFrame)
        switch dock.edge {
        case .left: frame.origin.x = limits.minX
        case .right: frame.origin.x = limits.maxX
        case .bottom: frame.origin.y = limits.minY
        case .top: frame.origin.y = limits.maxY
        }
        return PetEdgeDock(screenID: screen.id, edge: dock.edge, expandedFrame: frame)
    }

    static func handleFrame(for dock: PetEdgeDock, in screen: PetEdgeScreen) -> CGRect {
        let visible = screen.visibleFrame
        let size = CGSize(width: min(handleSize, visible.width), height: min(handleSize, visible.height))
        var origin = CGPoint(x: min(max(dock.expandedFrame.midX - size.width / 2, visible.minX), visible.maxX - size.width),
                             y: min(max(dock.expandedFrame.midY - size.height / 2, visible.minY), visible.maxY - size.height))
        switch dock.edge {
        case .left: origin.x = visible.minX
        case .right: origin.x = visible.maxX - size.width
        case .bottom: origin.y = visible.minY
        case .top: origin.y = visible.maxY - size.height
        }
        return CGRect(origin: origin, size: size)
    }

    /// Reveals the full canvas, including error bubbles, inside the usable area.
    /// The original docking position is retained separately for the next hide.
    static func revealedFrame(for dock: PetEdgeDock, in screen: PetEdgeScreen) -> CGRect {
        let visible = screen.visibleFrame
        let frame = dock.expandedFrame
        return CGRect(x: min(max(frame.minX, visible.minX), max(visible.minX, visible.maxX - frame.width)),
                      y: min(max(frame.minY, visible.minY), max(visible.minY, visible.maxY - frame.height)),
                      width: frame.width, height: frame.height)
    }

    static func clamped(_ origin: CGPoint, size: CGSize, scale: CGFloat, in visible: CGRect) -> CGPoint {
        let limits = expandedLimits(size: size, scale: scale, in: visible)
        return CGPoint(x: min(max(origin.x, limits.minX), limits.maxX),
                       y: min(max(origin.y, limits.minY), limits.maxY))
    }

    private static func expandedLimits(size: CGSize, scale: CGFloat, in visible: CGRect) -> CGRect {
        let minX = visible.minX - 60 * scale
        let maxX = max(minX, visible.maxX - size.width + 60 * scale)
        let minY = visible.minY - 22 * scale
        let maxY = max(minY, visible.maxY - size.height)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }

    private static func distanceSquared(_ point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}

/// Pending errors pin the pet open independently of the displayed aggregate
/// state, which may currently be waiting for approval in a different session.
struct PetEdgeHidingState: Equatable {
    private(set) var dock: PetEdgeDock?
    private(set) var hasPendingError = false
    private(set) var hasCompletionNotice = false
    private(set) var isRevealed = false
    private(set) var isDragging = false

    var isPinnedOpen: Bool { hasPendingError || hasCompletionNotice }
    var isCollapsed: Bool { dock != nil && !isRevealed && !isPinnedOpen && !isDragging }

    mutating func finishDrag(at dock: PetEdgeDock?) {
        self.dock = dock
        isDragging = false
        isRevealed = false
    }

    mutating func beginDrag() {
        dock = nil
        isDragging = true
        isRevealed = false
    }

    mutating func reveal() { isRevealed = true }

    mutating func pointerLeft() {
        guard !isDragging else { return }
        isRevealed = false
    }

    mutating func setPendingError(_ value: Bool) { hasPendingError = value }

    mutating func setCompletionNotice(_ value: Bool) { hasCompletionNotice = value }

    mutating func relocate(to dock: PetEdgeDock) { self.dock = dock }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
