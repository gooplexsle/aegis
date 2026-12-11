import AppKit
import PetCore

/// 像素程序员渲染器：本地生图得到的底图（量化成像素网格，见 scripts/pixel/）+ 代码换部件。
/// 每帧算出 PixelPose，组合变化时才重新合成（带缓存）；状态切换交叉淡化 200ms + 8% 挤压。
@MainActor
final class PixelPetRenderer: PetRenderer {
    let rootLayer = CALayer()
    private let skin: Skin
    private let composer = PixelComposer()
    private let stage = CALayer()
    private let current = CALayer()
    private let previous = CALayer()
    private let bubble: BubbleLayer

    /// 每个底图像素 1.5pt：114×113 → 171×169.5pt，头顶低于气泡锚点 (y=190)。
    static let pixel: CGFloat = 1.5
    static let transition: CFTimeInterval = 0.2
    /// 离屏快照时 CALayer.render(in:) 不认 magnificationFilter，需 CPU 先放大。
    static var upscaleForSnapshot = false
    private var artRect: CGRect {
        let w = CGFloat(PixelComposer.width) * Self.pixel, h = CGFloat(PixelComposer.height) * Self.pixel
        return CGRect(x: (Canvas.size.width - w) / 2, y: 4, width: w, height: h)
    }

    private(set) var snapshot = PetSnapshot.initial
    private(set) var visual: VisualState = .offline
    private var hasVisual = false
    var waitingBias: TimeInterval = 0
    var skinName: String { skin.name }
    var liveParticles: Int { bits.count }

    private var lastTime: CFTimeInterval?
    private var stateStart: CFTimeInterval = 0
    private var transitionStart: CFTimeInterval = -10
    private var lastPulse = 0
    private var hop: Hop?
    private var lastHopDY: CGFloat = 0
    private var nextHop: CFTimeInterval = .infinity
    private var pulse = JitterOscillator(period: 1.2...1.2)
    private var breath = JitterOscillator(period: 2.8...3.4)
    private var sway = JitterOscillator(period: 2.2...2.8)
    private var blink = RandomTimer(2.4...5.0)
    private var blinkUntil: CFTimeInterval = -1
    private var glance = RandomTimer(5...9)
    private var glanceUntil: CFTimeInterval = -1
    private var glanceDX = 0
    private var gaze = (x: 0, y: 0)

    // 打字
    private var nextKey: CFTimeInterval = 0
    private var burstLeft = 0
    private var lastHand = 0
    private var handUntil: CFTimeInterval = 0
    private var keyCount = 0
    private struct Bit { var glyph: Int; var x: Double; var y: Double; var vx: Double; var born: CFTimeInterval }
    private var bits: [Bit] = []

    private var shown: PixelPose?
    private var shownSolid: [Bool] = []
    private var busy = false
    /// 状态切换交叉淡化进度（0→1，过渡检查用）。
    private(set) var fadeProgress: CGFloat = 1

    init(skin: Skin) {
        self.skin = skin
        bubble = BubbleLayer(skin: skin)
        rootLayer.bounds = CGRect(origin: .zero, size: Canvas.size)
        rootLayer.anchorPoint = .zero
        rootLayer.position = .zero
        stage.frame = rootLayer.bounds
        for layer in [previous, current] {
            layer.anchorPoint = CGPoint(x: 0.5, y: 0)
            layer.bounds = CGRect(origin: .zero, size: artRect.size)
            layer.position = CGPoint(x: artRect.midX, y: artRect.minY)
            layer.magnificationFilter = .nearest
            layer.minificationFilter = .nearest
            layer.shadowOffset = .zero
            layer.shadowRadius = 3
            layer.shadowOpacity = 0
            stage.addSublayer(layer)
        }
        previous.opacity = 0
        rootLayer.addSublayer(stage)
        rootLayer.addSublayer(bubble.root)
    }

    var preferredFPS: Int { busy ? 60 : visual.fps }

    var debugName: String {
        if case .approval(let level) = visual { return "approval(\(level))" }
        return "\(visual)"
    }

    // MARK: - 输入

    func apply(_ next: PetSnapshot) {
        let time = lastTime ?? CACurrentMediaTime()
        if next.toolPulse > lastPulse { burstLeft = 8; nextKey = min(nextKey, time) }
        lastPulse = next.toolPulse
        snapshot = next
        evaluateVisual(at: time)
        if let content = BubbleLayer.makeContent(for: visual, snapshot: snapshot) { bubble.show(content) } else { bubble.hide() }
    }

    func poke() { hop = Hop(start: lastTime ?? CACurrentMediaTime(), amplitude: 0.5) }

    func suspend() {
        lastTime = nil
        bits.removeAll()
    }

    func setContentsScale(_ scale: CGFloat) {
        for layer in [previous, current] { layer.contentsScale = scale }
        bubble.setContentsScale(scale)
    }

    func hitTest(_ point: CGPoint) -> HitTarget? {
        if let frame = bubble.frame, frame.contains(point) { return .bubble }
        let rect = artRect
        guard rect.contains(point), !shownSolid.isEmpty else { return nil }
        let x = Int((point.x - rect.minX) / Self.pixel)
        let y = PixelComposer.height - 1 - Int((point.y - rect.minY) / Self.pixel)
        for dy in -2...2 {
            for dx in -2...2 {
                let px = x + dx, py = y + dy
                guard (0..<PixelComposer.width).contains(px), (0..<PixelComposer.height).contains(py) else { continue }
                if shownSolid[py * PixelComposer.width + px] { return .pet }
            }
        }
        return nil
    }

    // MARK: - 状态

    private func evaluateVisual(at time: CFTimeInterval) {
        let waited = Date().timeIntervalSince(snapshot.stateSince) + waitingBias
        let next = VisualState.from(snapshot.state, waitingFor: waited)
        guard next != visual || !hasVisual else { return }
        let first = !hasVisual
        hasVisual = true
        visual = next
        stateStart = time
        if !first {
            previous.contents = current.contents
            previous.opacity = 1
            transitionStart = time
        }
        switch next {
        case .approval(level: 0), .approval(level: 1), .waitingInput, .done:
            hop = Hop(start: time, amplitude: next == .done ? 0.85 : 1)
            nextHop = time + 2.6
        default:
            nextHop = .infinity
        }
    }

    // MARK: - 每帧

    func update(time: CFTimeInterval, mouse: CGPoint?, screenCenter: CGPoint?) {
        let dt = lastTime.map { min(max(time - $0, 0), 0.1) } ?? 1.0 / 60
        lastTime = time
        evaluateVisual(at: time)
        pulse.advance(dt, rate: visual == .approval(level: 1) ? 1.7 : 1)
        let sleepy = visual == .offline || visual == .approval(level: 2)
        breath.advance(dt, rate: sleepy ? 0.6 : (visual == .approval(level: 1) ? 1.6 : 1))
        sway.advance(dt)

        if time >= nextHop {
            switch visual {
            case .approval(level: 0): hop = Hop(start: time, amplitude: 0.8); nextHop = time + 2.6 * jitter()
            case .approval(level: 1): hop = Hop(start: time, amplitude: 1.0); nextHop = time + 1.4 * jitter()
            case .waitingInput: hop = Hop(start: time, amplitude: 0.55); nextHop = time + 3.6 * jitter()
            case .done: hop = Hop(start: time, amplitude: 0.6); nextHop = time + 2.2 * jitter()
            default: nextHop = .infinity
            }
        }

        var sx: CGFloat = 1, sy: CGFloat = 1, dy: CGFloat = 0
        let k = clamp01(CGFloat((time - transitionStart) / Self.transition))
        let ease = CGFloat(CubicBezier.transition(Double(k)))
        sx += 0.06 * (1 - ease) * sin(.pi * k)
        sy -= 0.08 * (1 - ease) * sin(.pi * k)
        var hopVelocity: CGFloat = 0
        if let active = hop, let sample = active.sample(at: time) {
            sx *= sample.sx
            sy *= sample.sy
            dy = (sample.dy / Self.pixel).rounded() * Self.pixel
            hopVelocity = sample.dy - lastHopDY
            lastHopDY = sample.dy
        } else {
            hop = nil
            lastHopDY = 0
        }

        var pose = makePose(time: time, dt: dt, mouse: mouse)
        // 跟随：起跳时头慢半拍（往下坠 1px），落地时往下压。
        if hopVelocity > 0.4 { pose.headDY += 1 } else if hopVelocity < -0.4 { pose.headDY -= 1 }
        show(pose)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let transform = CATransform3DScale(CATransform3DMakeTranslation(0, dy, 0), sx, sy, 1)
        current.transform = transform
        previous.transform = transform
        current.opacity = 1
        previous.opacity = Float(1 - ease)
        fadeProgress = ease
        applyGlow()
        bubble.update(dt: CGFloat(dt))
        CATransaction.commit()

        busy = k < 1 || hop != nil || bubble.isSettling || !bits.isEmpty
    }

    private func jitter() -> Double { Double.random(in: 0.85...1.15) }

    private func show(_ pose: PixelPose) {
        guard pose != shown, let entry = composer.image(for: pose) else { return }
        shown = pose
        shownSolid = entry.solid
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        current.contents = Self.upscaleForSnapshot ? Self.upscale(entry.image, by: 4) : entry.image
        CATransaction.commit()
    }

    static func upscale(_ image: CGImage, by factor: Int) -> CGImage {
        let w = image.width * factor, h = image.height * factor
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    private func applyGlow() {
        let pal = skin.palette
        let t = (pulse.sine + 1) / 2
        let color: CGColor?
        var strength: Float = 0
        switch visual {
        case .approval(level: 0), .waitingInput:
            color = HexColor.mix(pal.outlineWait, pal.outlineWaitEnd, t).cgColor()
            strength = Float(0.55 + 0.45 * t)
        case .approval(level: 1):
            color = pal.outlineUrgent.cgColor()
            strength = Float(0.6 + 0.4 * t)
        case .error:
            color = pal.outlineError.cgColor()
            strength = 0.7
        default:
            color = nil
        }
        for layer in [current, previous] {
            layer.shadowColor = color
            layer.shadowOpacity = strength
            layer.shadowRadius = 2 + 2 * t
        }
    }
}

// MARK: - 每个状态怎么动：只产出 PixelPose（离散部件），合成交给 PixelComposer。

extension PixelPetRenderer {
    private func makePose(time: CFTimeInterval, dt: Double, mouse: CGPoint?) -> PixelPose {
        var pose = PixelPose()
        let age = time - stateStart
        // 环境动作：呼吸（身体 0/1px）、眨眼、偶尔左右张望。
        pose.bodyDY = breath.sine > 0.35 ? 1 : 0
        if blink.fire(dt) { blinkUntil = time + 0.13 }
        let blinking = time < blinkUntil
        updateGaze(mouse: mouse, time: time, dt: dt)

        switch visual {
        case .idle:
            pose.eyes = blinking ? .closed : .open
            (pose.gazeX, pose.gazeY) = (gaze.x, gaze.y)
            if time < glanceUntil { pose.headDX = glanceDX }

        case .thinking:
            pose.eyes = blinking ? .closed : .open
            pose.gazeX = sway.sine > 0 ? 1 : -1
            pose.gazeY = -1
            pose.headDX = sway.sine > 0.5 ? 1 : 0
            pose.mouth = .flat
            pose.props = [.dots(count: Int(age * 2.6) % 4)]

        case .streaming, .toolRunning:
            let frantic = typeKeys(time: time)
            pose.eyes = blinking ? .closed : .open
            pose.gazeY = 1
            pose.gazeX = gaze.x
            let lift = frantic ? 2 : 1
            if time < handUntil {
                if lastHand == 0 { pose.leftHandDY = lift } else { pose.rightHandDY = lift }
            }
            // 点头跟着敲键节奏（每两下一次）。
            pose.headDY = keyCount % 4 < 2 && time < handUntil ? 1 : 0
            if visual == .toolRunning {
                pose.props = [.gear(frame: Int(age * (frantic ? 20 : 9)) % 8)]
                if frantic { pose.mouth = .flat }
            }
            pose.props += bitProps(time: time, dt: dt)

        case .approval(let level) where level < 2:
            // 举手挥动 + 感叹号；30s 后"着急"：红色双叹号、冒汗、嘴巴发抖、挥得更快。
            let urgent = level == 1
            pose.eyes = blinking && !urgent ? .closed : .open
            pose.arm = .wave(Int(age * (urgent ? 5.5 : 2.6)) % 2)
            pose.mouth = urgent ? .wavy : .smallO
            let bob = Int(age * (urgent ? 4 : 2)) % 2
            pose.props = [.bang(count: urgent ? 2 : 1, dy: -bob, red: urgent)]
            if urgent { pose.props.append(.sweat(dy: Int(age * 5) % 6)) }

        case .approval:
            // 2 分钟后：举牌打盹。
            pose.eyes = .sleepy
            pose.arm = .sign
            pose.headDY = 2
            pose.mouth = .flat
            pose.props = [.zzz(phase: Int(age * 4) % 12, left: true)]

        case .waitingInput:
            pose.eyes = blinking ? .closed : .open
            pose.arm = .raise
            pose.props = [.question(dy: -(Int(age * 2) % 2))]

        case .done:
            pose.eyes = .happy
            pose.mouth = .open
            pose.arm = .cheer(Int(age * 3.2) % 2)
            pose.props = [.sparkles(phase: Int(age * 8) % 8)]

        case .error:
            pose.eyes = .dizzy
            pose.mouth = .frown
            pose.tint = .error
            pose.props = [.cross]
            // 刚出错时左右抖 0.6s。
            if age < 0.6 { pose.headDX = Int(age * 20) % 2 == 0 ? -1 : 1 }

        case .offline:
            pose.eyes = .sleepy
            pose.headDY = 2
            pose.mouth = .flat
            pose.tint = .offline
            pose.props = [.zzz(phase: Int(age * 2.5) % 12, left: false)]
        }
        // 举手类状态的前 0.1s 先停在"抬到一半"，避免胳膊从桌上瞬移到头顶。
        if pose.arm != .none, age < 0.1 { pose.arm = .lift(both: pose.arm.raisesLeft) }
        return pose
    }
}

// MARK: - 视线、打字、飘字

extension PixelPetRenderer {
    /// 视线：鼠标相对头部中心超过 ±60pt 时眼睛偏 1px（底图上约等于 ±20°）；等待态锁定正中。
    private func updateGaze(mouse: CGPoint?, time: CFTimeInterval, dt: Double) {
        switch visual {
        case .approval, .waitingInput, .done:
            gaze = (0, 0)
            return
        default: break
        }
        if glance.fire(dt), time >= glanceUntil {
            glanceDX = Bool.random() ? 1 : -1
            glanceUntil = time + Double.random(in: 0.8...1.4)
        }
        guard let mouse else {
            gaze = (time < glanceUntil ? glanceDX : 0, 0)
            return
        }
        let head = CGPoint(x: artRect.minX + 57 * Self.pixel, y: artRect.minY + CGFloat(PixelComposer.height - 53) * Self.pixel)
        let dx = mouse.x - head.x, dy = mouse.y - head.y
        // 迟滞：已偏的方向要回到 40pt 内才归中，避免在阈值附近抖动。
        func axis(_ value: CGFloat, _ current: Int) -> Int {
            if value > 60 || (current == 1 && value > 40) { return 1 }
            if value < -60 || (current == -1 && value < -40) { return -1 }
            return 0
        }
        gaze = (axis(dx, gaze.x), -axis(dy, -gaze.y))
    }

    /// 敲键盘：两手交替抬起；工具事件后连敲 8 下（13Hz、抬 2px）。返回是否处于"疯狂"连击。
    private func typeKeys(time: CFTimeInterval) -> Bool {
        let frantic = burstLeft > 0
        guard time >= nextKey else { return frantic }
        let rate = frantic ? 13.0 : (visual == .streaming ? 8.0 : 5.5)
        nextKey = max(nextKey, time - 0.2) + (1 / rate) * jitter()
        lastHand = Double.random(in: 0..<1) < 0.18 ? lastHand : 1 - lastHand
        handUntil = time + 0.55 / rate
        keyCount += 1
        if burstLeft > 0 { burstLeft -= 1 }
        // 每次敲键有概率从屏幕两侧冒出一个代码字符。
        if Double.random(in: 0..<1) < (frantic ? 0.6 : 0.3) {
            let left = Bool.random()
            bits.append(Bit(glyph: Int.random(in: 0..<4), x: left ? Double.random(in: 14...24) : Double.random(in: 86...98),
                            y: 70, vx: left ? -4 : 4, born: time))
        }
        return frantic
    }

    /// 代码字符上飘 0.9s 后消失（离散到像素格）。
    private func bitProps(time: CFTimeInterval, dt: Double) -> [PixelPose.Prop] {
        bits.removeAll { time - $0.born > 0.9 }
        if bits.count > 6 { bits.removeFirst(bits.count - 6) }
        return bits.map { bit in
            let age = time - bit.born
            return .bit(glyph: bit.glyph, x: Int(bit.x + bit.vx * age), y: Int(bit.y - 30 * age))
        }
    }
}
