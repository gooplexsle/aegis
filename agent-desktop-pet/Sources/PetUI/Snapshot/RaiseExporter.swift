import AppKit
import ImageIO
import UniformTypeIdentifiers

/// `PetX --export-raise <dir>`：把"举手"类动作切成透明背景的帧图。
/// 每个动作导出：逐帧 PNG、横向拼接的 sprite 条、循环 GIF。
/// 帧直接来自 PixelComposer，与桌宠运行时画面逐像素一致；画布固定 114×113，各帧可直接对齐叠放。
@MainActor
enum RaiseExporter {
    struct Clip {
        let name: String
        let frames: [PixelPose]
        /// 每帧时长（秒），与运行时节奏一致。
        let seconds: Double
    }

    static var clips: [Clip] {
        func pose(_ arm: PixelPose.Arm, mouth: PixelPose.Mouth = .base, eyes: PixelPose.Eyes = .open,
                  headDY: Int = 0, props: [PixelPose.Prop] = []) -> PixelPose {
            var pose = PixelPose()
            pose.arm = arm
            pose.mouth = mouth
            pose.eyes = eyes
            pose.headDY = headDY
            pose.props = props
            return pose
        }
        return [
            // 等你确认：挥手 2.6Hz。
            Clip(name: "wave", frames: [
                pose(.wave(0), mouth: .smallO, props: [.bang(count: 1, dy: 0, red: false)]),
                pose(.wave(1), mouth: .smallO, props: [.bang(count: 1, dy: -1, red: false)]),
            ], seconds: 1 / 2.6),
            // 着急（30s 后）：挥手 5.5Hz、红色双叹号、冒汗。
            Clip(name: "wave-urgent", frames: (0..<6).map { i in
                pose(.wave(i % 2), mouth: .wavy,
                     props: [.bang(count: 2, dy: -(i % 2), red: true), .sweat(dy: i)])
            }, seconds: 1 / 5.5),
            // 等你回答：举手不动，问号上下浮动。
            Clip(name: "raise", frames: [
                pose(.raise, props: [.question(dy: 0)]),
                pose(.raise, props: [.question(dy: -1)]),
            ], seconds: 0.5),
            // 打盹（2min 后）：举牌，zzz 上飘。
            Clip(name: "sign", frames: (0..<12).map { i in
                pose(.sign, mouth: .flat, eyes: .sleepy, headDY: 2, props: [.zzz(phase: i, left: true)])
            }, seconds: 0.25),
            // 完成：双手欢呼 3.2Hz。
            Clip(name: "cheer", frames: (0..<8).map { i in
                pose(.cheer(i % 2), mouth: .open, eyes: .happy, props: [.sparkles(phase: i)])
            }, seconds: 1 / 3.2),
            // 只有手臂动作、不带道具和表情变化，方便二次加工。
            Clip(name: "arms-only", frames: [
                pose(.lift(both: false)), pose(.wave(0)), pose(.wave(1)), pose(.raise), pose(.sign), pose(.lift(both: true)), pose(.cheer(0)), pose(.cheer(1)),
            ], seconds: 0.4),
        ]
    }

    static func run(directory: String, scale: Int) -> Int32 {
        let root = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        let composer = PixelComposer()
        var count = 0
        for clip in clips {
            let dir = root.appendingPathComponent(clip.name)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let images = clip.frames.compactMap { composer.image(for: $0)?.image }
                .map { PixelPetRenderer.upscale($0, by: scale) }
            for (index, image) in images.enumerated() {
                SnapshotExporter.write(image, to: dir.appendingPathComponent(String(format: "%@-%02d.png", clip.name, index)))
            }
            if let strip = strip(images) { SnapshotExporter.write(strip, to: dir.appendingPathComponent("\(clip.name)-strip.png")) }
            writeGIF(images, seconds: clip.seconds, to: dir.appendingPathComponent("\(clip.name).gif"))
            count += images.count
            print("\(clip.name): \(images.count) 帧 × \(String(format: "%.0f", clip.seconds * 1000))ms → \(dir.path)")
        }
        print("共 \(count) 帧，\(PixelComposer.width * scale)×\(PixelComposer.height * scale)px，透明背景")
        return 0
    }

    private static func strip(_ images: [CGImage]) -> CGImage? {
        guard let first = images.first else { return nil }
        let w = first.width, h = first.height
        guard let ctx = CGContext(data: nil, width: w * images.count, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        for (index, image) in images.enumerated() {
            ctx.draw(image, in: CGRect(x: index * w, y: 0, width: w, height: h))
        }
        return ctx.makeImage()
    }

    private static func writeGIF(_ images: [CGImage], seconds: Double, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString,
                                                         images.count, nil) else { return }
        let loop = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary
        CGImageDestinationSetProperties(dest, loop)
        let frame = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: seconds,
                                                      kCGImagePropertyGIFUnclampedDelayTime: seconds]] as CFDictionary
        for image in images { CGImageDestinationAddImage(dest, image, frame) }
        CGImageDestinationFinalize(dest)
    }
}
