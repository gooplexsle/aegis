import CoreGraphics
import QuartzCore

/// 自定义三次贝塞尔缓动（与 CSS cubic-bezier 等价），x→y 用牛顿迭代求解。
struct CubicBezier {
    let p1x: Double, p1y: Double, p2x: Double, p2y: Double

    func callAsFunction(_ x: Double) -> Double {
        let x = min(max(x, 0), 1)
        var t = x
        for _ in 0..<6 {
            let dx = sample(t, p1x, p2x) - x
            let d = slope(t, p1x, p2x)
            if abs(dx) < 1e-5 || abs(d) < 1e-6 { break }
            t -= dx / d
        }
        return sample(min(max(t, 0), 1), p1y, p2y)
    }

    private func sample(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let u = 1 - t
        return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
    }

    private func slope(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let u = 1 - t
        return 3 * u * u * a + 6 * u * t * (b - a) + 3 * t * t * (1 - b)
    }

    var timingFunction: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: Float(p1x), Float(p1y), Float(p2x), Float(p2y))
    }

    /// 状态过渡：快起慢收。
    static let transition = CubicBezier(p1x: 0.3, p1y: 0.0, p2x: 0.15, p2y: 1.0)
    /// 道具弹出：带一点过冲。
    static let pop = CubicBezier(p1x: 0.34, p1y: 1.45, p2x: 0.64, p2y: 1.0)
    /// 下落 / 加速。
    static let fall = CubicBezier(p1x: 0.55, p1y: 0.0, p2x: 0.9, p2y: 0.45)
    /// 上升 / 减速。
    static let rise = CubicBezier(p1x: 0.1, p1y: 0.55, p2x: 0.4, p2y: 1.0)
    /// 柔和往返。
    static let soft = CubicBezier(p1x: 0.45, p1y: 0.05, p2x: 0.25, p2y: 1.0)
}

@inline(__always) func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
@inline(__always) func clamp01(_ v: CGFloat) -> CGFloat { min(max(v, 0), 1) }

/// 临界附近阻尼弹簧（半隐式欧拉，按固定子步长积分，帧率无关）。
struct Spring {
    var value: CGFloat
    var velocity: CGFloat = 0
    var stiffness: CGFloat
    var damping: CGFloat

    init(_ value: CGFloat = 0, stiffness: CGFloat = 170, dampingRatio: CGFloat = 0.75) {
        self.value = value
        self.stiffness = stiffness
        damping = 2 * dampingRatio * stiffness.squareRoot()
    }

    mutating func step(to target: CGFloat, dt: CGFloat) {
        var remaining = min(dt, 0.1)
        while remaining > 0 {
            let h = min(remaining, 1.0 / 240.0)
            let force = -stiffness * (value - target) - damping * velocity
            velocity += force * h
            value += velocity * h
            remaining -= h
        }
    }
}

/// 周期带 ±jitter 随机抖动的振荡器：每过一个周期重新抽一次周期长度，相位连续。
struct JitterOscillator {
    private(set) var phase: Double = .random(in: 0..<1)
    private var period: Double
    let base: ClosedRange<Double>
    let jitter: Double

    init(period: ClosedRange<Double>, jitter: Double = 0.15) {
        base = period
        self.jitter = jitter
        self.period = Double.random(in: period)
    }

    mutating func advance(_ dt: Double, rate: Double = 1) {
        phase += dt * rate / period
        if phase >= 1 {
            phase -= floor(phase)
            period = Double.random(in: base) * (1 + Double.random(in: -jitter...jitter))
        }
    }

    var sine: CGFloat { CGFloat(sin(phase * 2 * .pi)) }
}

/// 随机间隔触发器（眨眼、小动作）。
struct RandomTimer {
    private var remaining: Double
    let range: ClosedRange<Double>

    init(_ range: ClosedRange<Double>) {
        self.range = range
        remaining = Double.random(in: range)
    }

    /// 推进时间，到点返回 true 并重置。
    mutating func fire(_ dt: Double) -> Bool {
        remaining -= dt
        guard remaining <= 0 else { return false }
        remaining = Double.random(in: range)
        return true
    }

    mutating func reset(within range: ClosedRange<Double>? = nil) {
        remaining = Double.random(in: range ?? self.range)
    }
}

/// 起跳：预备下蹲（anticipation）→ 腾空拉伸 → 落地压扁回弹（squash & stretch，幅度 6–12%）。
struct Hop {
    let start: CFTimeInterval
    let amplitude: CGFloat
    static let anticipation = 0.13
    static let air = 0.34
    static let settle = 0.65
    static var duration: Double { anticipation + air + settle }

    struct Sample { var dy: CGFloat = 0; var sx: CGFloat = 1; var sy: CGFloat = 1 }

    func sample(at time: CFTimeInterval) -> Sample? {
        let t = time - start
        guard t >= 0, t < Self.duration else { return nil }
        let squash = 0.1 * min(amplitude, 1.2) // ≤12%
        var out = Sample()
        if t < Self.anticipation {
            let k = CGFloat(CubicBezier.soft(t / Self.anticipation))
            out.sy = 1 - squash * k
            out.sx = 1 + squash * 0.8 * k
        } else if t < Self.anticipation + Self.air {
            let u = CGFloat((t - Self.anticipation) / Self.air)
            out.dy = 15 * amplitude * 4 * u * (1 - u)
            let stretch = 0.09 * min(amplitude, 1.2) * (1 - sin(.pi * u))
            out.sy = 1 + stretch
            out.sx = 1 - stretch * 0.65
        } else {
            let v = CGFloat(t - Self.anticipation - Self.air)
            let wobble = squash * exp(-7 * v) * cos(22 * v)
            out.sy = 1 - wobble
            out.sx = 1 + wobble * 0.8
        }
        return out
    }
}

/// 敲一下键盘：抬手 → 落下 → 微回弹。返回手臂角度增量（负值 = 抬起）。
