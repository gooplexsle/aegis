import AppKit
import CoreVideo
import QuartzCore

/// 动画时钟：macOS 14+ 用 NSView 提供的 CADisplayLink，macOS 13 用 CVDisplayLink。不用 Timer。
@MainActor
final class DisplayClock {
    typealias Tick = @MainActor (CFTimeInterval) -> Void

    private let onTick: Tick
    private weak var view: NSView?
    private var link: AnyObject?
    private var cvLink: CVDisplayLink?
    private(set) var isRunning = false
    private var fps = 60

    init(view: NSView, onTick: @escaping Tick) {
        self.view = view
        self.onTick = onTick
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        if #available(macOS 14.0, *) {
            startModern()
        } else {
            startLegacy()
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        if #available(macOS 14.0, *) {
            (link as? CADisplayLink)?.invalidate()
        } else if let cvLink {
            CVDisplayLinkStop(cvLink)
        }
        link = nil
        cvLink = nil
    }

    /// 只在支持的系统上生效（14+ 的 preferredFrameRateRange）。
    func setPreferredFPS(_ value: Int) {
        guard value != fps else { return }
        fps = value
        if #available(macOS 14.0, *), let display = link as? CADisplayLink {
            display.preferredFrameRateRange = Self.range(for: value)
        }
    }

    @available(macOS 14.0, *)
    private static func range(for fps: Int) -> CAFrameRateRange {
        CAFrameRateRange(minimum: Float(fps) * 0.8, maximum: Float(fps), preferred: Float(fps))
    }

    @available(macOS 14.0, *)
    private func startModern() {
        guard let view else { return }
        let display = view.displayLink(target: self, selector: #selector(step(_:)))
        display.preferredFrameRateRange = Self.range(for: fps)
        display.add(to: .main, forMode: .common)
        link = display
    }

    @available(macOS 14.0, *)
    @objc private func step(_ display: CADisplayLink) {
        onTick(display.targetTimestamp)
    }

    private func startLegacy() {
        var created: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&created)
        guard let created else { return }
        let box = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(created, { _, _, _, _, _, context in
            guard let context else { return kCVReturnSuccess }
            let clock = Unmanaged<DisplayClock>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { clock.legacyFire() }
            }
            return kCVReturnSuccess
        }, box)
        CVDisplayLinkStart(created)
        cvLink = created
    }

    private var lastLegacyFire: CFTimeInterval = 0

    private func legacyFire() {
        guard isRunning else { return }
        // CVDisplayLink 固定跟随屏幕刷新率，这里按目标帧率丢帧。
        let now = CACurrentMediaTime()
        guard now - lastLegacyFire >= 0.9 / Double(fps) else { return }
        lastLegacyFire = now
        onTick(now)
    }
}
