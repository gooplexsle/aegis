import AppKit
import PetCore
import SwiftUI
import UniformTypeIdentifiers

/// `PetX --snapshot <dir>`：离屏渲染每个视觉状态的 PNG + 总览图，并检查状态过渡没有"硬切"。
/// 说明：CALayer.render(in:) 不渲染 CAEmitterLayer，粒子只能实机看。
@MainActor
enum SnapshotExporter {
    static let cases: [(String, PetState, TimeInterval)] = [
        ("idle", .idle, 0), ("thinking", .thinking, 0), ("streaming", .streaming, 0),
        ("toolRunning", .toolRunning, 0), ("approval", .waitingApproval, 0),
        ("approval-urgent", .waitingApproval, 35), ("approval-doze", .waitingApproval, 125),
        ("waitingInput", .waitingInput, 0), ("done", .done, 0), ("error", .error, 0), ("offline", .offline, 0)
    ]

    static func run(directory: String) -> Int32 {
        let dir = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        PixelPetRenderer.upscaleForSnapshot = true
        exportSheet(dir: dir)
        exportSettings(dir: dir)
        let report = transitionReport()
        try? report.write(to: dir.appendingPathComponent("transitions.txt"), atomically: true, encoding: .utf8)
        print(report)
        print("snapshots → \(dir.path)")
        return report.contains("FAIL") ? 1 : 0
    }

    static func exportSheet(dir: URL) {
        var images: [(String, CGImage)] = []
        for (name, state, waited) in cases {
            let renderer = RendererFactory.make()
            renderer.waitingBias = 0
            var time: CFTimeInterval = 100
            renderer.update(time: time, mouse: nil, screenCenter: nil) // 先建立时钟基准
            renderer.apply(snapshot(state, waited: waited))
            // 推进 2.2s，让入场跳跃 / 过渡结束。
            for _ in 0..<132 {
                time += 1.0 / 60
                renderer.update(time: time, mouse: CGPoint(x: 200, y: 160), screenCenter: CGPoint(x: 130, y: 400))
            }
            guard let image = render(renderer.rootLayer) else { continue }
            write(image, to: dir.appendingPathComponent("pet-\(name).png"))
            images.append((name, image))
        }
        if let sheet = contactSheet(images) { write(sheet, to: dir.appendingPathComponent("pet-sheet.png")) }
    }

    /// 设置窗口的离屏图（检查布局用）。
    static func exportSettings(dir: URL) {
        let model = SettingsModel()
        model.record(snapshot(.waitingApproval, waited: 0))
        model.visual = "approval(0)"
        let host = NSHostingView(rootView: SettingsView(model: model))
        host.frame = CGRect(x: 0, y: 0, width: 460, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let image = rep.cgImage { write(image, to: dir.appendingPathComponent("settings.png")) }
    }

    static func snapshot(_ state: PetState, waited: TimeInterval) -> PetSnapshot {
        var info = SessionInfo(id: "snap", cwd: MockScript.cwdA, now: Date().addingTimeInterval(-waited))
        info.state = state
        switch state {
        case .waitingApproval: info.waitingText = "Bash rm -rf .build && swift build"
        case .waitingInput: info.waitingText = "要用 SpriteKit 还是 CAShapeLayer？"
        case .retrying: info.waitingText = "Magpie 正在重试接口请求（第 2 次尝试）"
        case .error: info.waitingText = "swift build 失败：exit 1"
        default: break
        }
        return PetSnapshot(state: state, stateSince: Date().addingTimeInterval(-waited), primary: info,
                           sessions: [info], toolPulse: 0, notice: nil)
    }

    /// 每对相邻状态以 60fps 采样交叉淡化进度，检查：
    /// 1. 单帧变化 ≤ 35%（没有硬切）；
    /// 2. 过渡在 150–250ms 内完成（到达 98%）。
    static func transitionReport() -> String {
        let order: [PetState] = [.idle, .thinking, .streaming, .toolRunning, .retrying, .waitingApproval, .waitingInput,
                                 .done, .error, .offline, .idle]
        var lines = ["过渡检查（交叉淡化，60fps；阈值：单帧 ≤35%，完成时间 150–250ms）"]
        for (from, to) in zip(order, order.dropFirst()) {
            let renderer = PixelPetRenderer(skin: .coder)
            var time: CFTimeInterval = 100
            renderer.update(time: time, mouse: nil, screenCenter: nil)
            renderer.apply(snapshot(from, waited: 0))
            for _ in 0..<60 { time += 1.0 / 60; renderer.update(time: time, mouse: nil, screenCenter: nil) }
            renderer.apply(snapshot(to, waited: 0))
            var samples: [CGFloat] = [0]
            for _ in 0..<30 {
                time += 1.0 / 60
                renderer.update(time: time, mouse: nil, screenCenter: nil)
                samples.append(renderer.fadeProgress)
            }
            var worst: CGFloat = 0
            var settleFrame = 0
            for index in 1..<samples.count {
                worst = max(worst, samples[index] - samples[index - 1])
                if samples[index] < 0.98 { settleFrame = index + 1 }
            }
            let ms = Double(settleFrame) / 60 * 1000
            let pass = worst <= 0.35 && ms >= 150 && ms <= 250
            lines.append(String(format: "%@ %-16@ → %-16@ 最大单帧 %2.0f%%  完成 %3.0fms", pass ? "PASS" : "FAIL",
                                "\(from)", "\(to)", worst * 100, ms))
        }
        return lines.joined(separator: "\n")
    }

    static func render(_ layer: CALayer, scale: CGFloat = 2) -> CGImage? {
        let size = Canvas.size
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)
        return ctx.makeImage()
    }

    static func contactSheet(_ images: [(String, CGImage)]) -> CGImage? {
        let columns = 4, cell = CGSize(width: 520, height: 600)
        let rows = (images.count + columns - 1) / columns
        guard let ctx = CGContext(data: nil, width: Int(cell.width) * columns, height: Int(cell.height) * rows,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        for (index, (name, image)) in images.enumerated() {
            let x = CGFloat(index % columns) * cell.width
            let y = CGFloat(rows - 1 - index / columns) * cell.height
            ctx.draw(image, in: CGRect(x: x, y: y + 20, width: 520, height: 520))
            let label = NSAttributedString(string: name, attributes: [.font: NSFont.boldSystemFont(ofSize: 24)])
            let line = CTLineCreateWithAttributedString(label)
            ctx.textPosition = CGPoint(x: x + 16, y: y + 560)
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage()
    }

    static func write(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }
}
