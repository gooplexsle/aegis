import CoreGraphics
import Foundation

/// 把底图 + PixelPose 合成为一张 1× 的 RGBA 图。纯 CPU、无状态（除缓存），单帧 ~13k 像素。
/// 图层顺序：角色（身体 → 头）→ 举起的胳膊补丁 → 笔记本与桌子 → 道具。
final class PixelComposer {
    static let width = PixelArt.width
    static let height = PixelArt.height
    static let clear: UInt8 = 255

    /// 底图调色板之后追加的道具色（不受 error / offline 调色影响）。
    enum Extra: UInt8 {
        case white = 0, yellow, orange, red, darkRed, codeBlue, codeGreen, board, sweat, gear, sticker
        var index: UInt8 { UInt8(PixelArt.palette.count) + rawValue }
        static let colors: [UInt32] = [
            0xFFFFFFFF, 0xFFD23FFF, 0xFF8C1AFF, 0xFF3B30FF, 0xB3202BFF, 0x7FD1FFFF, 0x8BE28BFF,
            0xF3E2B8FF, 0x9FD8FFFF, 0xA9B1BCFF, 0xF66E17FF,
        ]
    }

    // 底图里用到的几个调色板下标（按颜色反查，避免把下标写死）。
    let outline: UInt8, skin: UInt8, hoodie: UInt8, hoodieDark: UInt8, mouthLine: UInt8, mouthFill: UInt8, tongue: UInt8
    private let base: [UInt8]
    private let eyeMask: [Bool]
    private var palettes: [PixelPose.Tint: [UInt32]] = [:]
    private var cache: [PixelPose: (image: CGImage, solid: [Bool])] = [:]

    // 区域（底图坐标，含端点）。
    static let leftEye = (x: 38...49, y: 48...58)
    static let rightEye = (x: 63...75, y: 48...58)
    static let mouthBox = (x: 51...63, y: 62...67)
    static let leftHand = (x: 30...34, y: 86...97)
    static let rightHand = (x: 79...83, y: 86...97)
    static let headRows = 0..<68

    init() {
        let keys = Array(PixelArt.keys)
        var pixels = [UInt8](repeating: Self.clear, count: Self.width * Self.height)
        for (y, row) in PixelArt.rows.enumerated() {
            for (x, char) in row.enumerated() where x < Self.width {
                if let index = keys.firstIndex(of: char) { pixels[y * Self.width + x] = UInt8(index) }
            }
        }
        base = pixels
        func find(_ rgb: UInt32) -> UInt8 {
            UInt8(PixelArt.palette.firstIndex { $0 >> 8 == rgb } ?? 0)
        }
        outline = find(0x01000A)
        skin = find(0xF8D0A7)
        hoodie = find(0x3977AB)
        hoodieDark = find(0x183B70)
        mouthLine = find(0x773D27)
        mouthFill = find(0x331212)
        tongue = find(0xE1755C)

        // 眼睛 = 镜片框内的深色 / 高光像素（不含肤色、镜框）。
        let eyeColors: Set<UInt8> = Set([0x01000A, 0xAFBFCE, 0xF6F7F7, 0xA85F48, 0x773D27, 0x18111F, 0x818793, 0x5F6070,
                                         0x4A5062, 0x331212].map(find))
        var mask = [Bool](repeating: false, count: pixels.count)
        for box in [Self.leftEye, Self.rightEye] {
            for y in box.y { for x in box.x where eyeColors.contains(pixels[y * Self.width + x]) { mask[y * Self.width + x] = true } }
        }
        eyeMask = mask
    }

    /// 笔记本 + 桌子：固定不动，压在角色上面。
    static func isStatic(_ x: Int, _ y: Int) -> Bool {
        (y >= 76 && (35...78).contains(x)) || y >= 99
    }

    func image(for pose: PixelPose) -> (image: CGImage, solid: [Bool])? {
        if let hit = cache[pose] { return hit }
        let pixels = compose(pose)
        guard let image = makeImage(pixels, tint: pose.tint) else { return nil }
        let entry = (image, pixels.map { $0 != Self.clear })
        if cache.count > 96 { cache.removeAll(keepingCapacity: true) }
        cache[pose] = entry
        return entry
    }

    // MARK: - 合成

    private func compose(_ pose: PixelPose) -> [UInt8] {
        var art = base
        var canvas = Canvas8(width: Self.width, height: Self.height)
        editEyes(&art, pose)
        editMouth(&art, pose.mouth)
        if !pose.arm.raisesRight { shiftHand(&art, Self.rightHand, dy: pose.rightHandDY) }
        if !pose.arm.raisesLeft { shiftHand(&art, Self.leftHand, dy: pose.leftHandDY) }

        // 身体（头部以下）跟随呼吸；头部再叠加点头 / 歪头。
        let headDY = pose.bodyDY + pose.headDY
        for y in 0..<Self.height {
            let isHead = Self.headRows.contains(y)
            let dx = isHead ? pose.headDX : 0, dy = isHead ? headDY : pose.bodyDY
            for x in 0..<Self.width where !Self.isStatic(x, y) {
                canvas.set(x + dx, y + dy, art[y * Self.width + x])
            }
        }
        // 头往上抬时补上脖子处露出的缝：重复头部最后一行。
        if headDY < pose.bodyDY {
            let last = Self.headRows.upperBound - 1
            for gap in (last + headDY + 1)...(last + pose.bodyDY) {
                for x in 0..<Self.width { canvas.set(x + pose.headDX, gap, art[last * Self.width + x]) }
            }
        }
        drawArms(&canvas, pose)
        for y in 0..<Self.height {
            for x in 0..<Self.width where Self.isStatic(x, y) { canvas.set(x, y, base[y * Self.width + x]) }
        }
        PixelGlyphs.stamp(PixelGlyphs.sticker, into: &canvas, x: 51, y: 86,
                          color: pose.tint == .error ? Extra.red.index : Extra.sticker.index, outline: nil)
        for prop in pose.props { PixelGlyphs.draw(prop, into: &canvas, composer: self) }
        return canvas.pixels
    }

    private func editEyes(_ art: inout [UInt8], _ pose: PixelPose) {
        let boxes = [Self.leftEye, Self.rightEye]
        let original = art
        // 先把眼睛抹成肤色，再按模式重画。
        for box in boxes {
            for y in box.y { for x in box.x where eyeMask[y * Self.width + x] { art[y * Self.width + x] = skin } }
        }
        func put(_ x: Int, _ y: Int, _ color: UInt8) {
            guard (0..<Self.width).contains(x), (0..<Self.height).contains(y) else { return }
            art[y * Self.width + x] = color
        }
        for box in boxes {
            let cx = (box.x.lowerBound + box.x.upperBound) / 2
            switch pose.eyes {
            case .open:
                // 视线：整只眼睛平移 ±1，裁剪在镜片框内。
                for y in box.y {
                    for x in box.x where eyeMask[y * Self.width + x] {
                        let nx = x + pose.gazeX, ny = y + pose.gazeY
                        if box.x.contains(nx), box.y.contains(ny) { put(nx, ny, original[y * Self.width + x]) }
                    }
                }
            case .closed:
                for x in (cx - 4)...(cx + 4) { put(x, 54, outline); put(x, 55, outline) }
            case .sleepy:
                // ︶ 形：两端上翘。
                for x in (cx - 4)...(cx + 4) { put(x, abs(x - cx) >= 4 ? 54 : 55, outline); put(x, 56, abs(x - cx) >= 4 ? skin : outline) }
            case .happy:
                // ^ 形，2px 粗。
                for dx in -5...5 {
                    let y = 51 + abs(dx)
                    put(cx + dx, y, outline); put(cx + dx, y + 1, outline)
                }
            case .dizzy:
                for d in -3...3 {
                    put(cx + d, 53 + d, outline); put(cx + d + 1, 53 + d, outline)
                    put(cx - d, 53 + d, outline); put(cx - d + 1, 53 + d, outline)
                }
            }
        }
    }

    private func editMouth(_ art: inout [UInt8], _ mouth: PixelPose.Mouth) {
        guard mouth != .base else { return }
        for y in Self.mouthBox.y { for x in Self.mouthBox.x where art[y * Self.width + x] != outline { art[y * Self.width + x] = skin } }
        func put(_ x: Int, _ y: Int, _ color: UInt8) { art[y * Self.width + x] = color }
        let line = mouthLine
        switch mouth {
        case .base: break
        case .flat:
            for x in 54...59 { put(x, 64, line) }
        case .smallO:
            for x in 55...58 { put(x, 63, line); put(x, 66, line) }
            for y in 64...65 { put(54, y, line); put(59, y, line); for x in 55...58 { put(x, y, mouthFill) } }
        case .open:
            for x in 52...61 { put(x, 63, line) }
            for x in 53...60 { put(x, 64, mouthFill) }
            for x in 54...59 { put(x, 65, mouthFill) }
            for x in 55...58 { put(x, 65, tongue); put(x, 66, line) }
            put(53, 65, line); put(60, 65, line); put(54, 66, line); put(59, 66, line)
        case .frown:
            for x in 55...58 { put(x, 63, line) }
            put(54, 64, line); put(53, 65, line); put(59, 64, line); put(60, 65, line)
        case .wavy:
            for x in 52...61 { put(x, (x % 2 == 0) ? 64 : 65, line) }
        }
    }

    /// 打字：手往上抬 dy 像素，空出来的行用深色填（手背后是阴影）。
    private func shiftHand(_ art: inout [UInt8], _ box: (x: ClosedRange<Int>, y: ClosedRange<Int>), dy: Int) {
        guard dy > 0 else { return }
        let original = art
        for y in box.y {
            for x in box.x {
                let source = y + dy
                art[y * Self.width + x] = source <= box.y.upperBound ? original[source * Self.width + x] : outline
            }
        }
    }

    // MARK: - 举手：本地 img2img 生成的整条胳膊（见 scripts/pixel/arm_patch.py），按身体呼吸一起上下

    /// 补丁里 ' ' = 不动，'.' = 擦成透明（原来搭在桌上的胳膊），其余 = 调色板下标。
    private static let armPatches: [String: (top: Int, pixels: [(x: Int, y: Int, color: UInt8)])] = {
        let keys = Array(PixelArt.keys)
        return PixelArt.arms.mapValues { arm in
            var pixels: [(x: Int, y: Int, color: UInt8)] = []
            for (row, line) in arm.rows.enumerated() {
                for (x, char) in line.enumerated() where char != " " {
                    let color = char == "." ? clear : UInt8(keys.firstIndex(of: char) ?? 0)
                    pixels.append((x, row, color))
                }
            }
            return (arm.top, pixels)
        }
    }()

    /// 举牌时手心位置（sign 补丁里拳头顶部）。
    static let signHand = (x: 103, y: 50)

    private func drawArms(_ canvas: inout Canvas8, _ pose: PixelPose) {
        guard let name = pose.arm.patchName, let patch = Self.armPatches[name] else { return }
        if pose.arm == .sign {
            // 牌子先画，拳头盖住杆子底部，看起来是握着的。
            PixelGlyphs.drawSign(into: &canvas, composer: self, handX: Self.signHand.x, handY: Self.signHand.y + pose.bodyDY)
        }
        for pixel in patch.pixels {
            canvas.force(pixel.x, patch.top + pixel.y + pose.bodyDY, pixel.color)
        }
    }

    // MARK: - 出图

    private func palette(for tint: PixelPose.Tint) -> [UInt32] {
        if let hit = palettes[tint] { return hit }
        let tinted = PixelArt.palette.map { color -> UInt32 in
            var r = Double(color >> 24 & 0xFF), g = Double(color >> 16 & 0xFF), b = Double(color >> 8 & 0xFF)
            let luma = 0.3 * r + 0.59 * g + 0.11 * b
            switch tint {
            case .normal: break
            case .error:
                // 变灰并略偏冷，道具（红叉）保持原色更醒目。
                r = r + (luma - r) * 0.6; g = g + (luma - g) * 0.6; b = b + (luma * 1.05 - b) * 0.6
            case .offline:
                r = (r + (luma - r) * 0.7) * 0.72; g = (g + (luma - g) * 0.7) * 0.72; b = (b + (luma - b) * 0.7) * 0.78
            }
            func c(_ v: Double) -> UInt32 { UInt32(max(0, min(255, v.rounded()))) }
            return c(r) << 24 | c(g) << 16 | c(b) << 8 | 0xFF
        } + Extra.colors
        palettes[tint] = tinted
        return tinted
    }

    private func makeImage(_ pixels: [UInt8], tint: PixelPose.Tint) -> CGImage? {
        let colors = palette(for: tint)
        var bytes = [UInt8](repeating: 0, count: pixels.count * 4)
        for (i, index) in pixels.enumerated() where index != Self.clear {
            let color = colors[Int(index)]
            bytes[i * 4] = UInt8(color >> 24 & 0xFF)
            bytes[i * 4 + 1] = UInt8(color >> 16 & 0xFF)
            bytes[i * 4 + 2] = UInt8(color >> 8 & 0xFF)
            bytes[i * 4 + 3] = 0xFF
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: Self.width, height: Self.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: Self.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// 调色板下标画布（255 = 透明），越界写入自动丢弃。
struct Canvas8 {
    let width: Int, height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = [UInt8](repeating: PixelComposer.clear, count: width * height)
    }

    mutating func set(_ x: Int, _ y: Int, _ color: UInt8) {
        guard color != PixelComposer.clear, x >= 0, y >= 0, x < width, y < height else { return }
        pixels[y * width + x] = color
    }

    /// 同 set，但允许写透明（擦除）。
    mutating func force(_ x: Int, _ y: Int, _ color: UInt8) {
        guard x >= 0, y >= 0, x < width, y < height else { return }
        pixels[y * width + x] = color
    }

    func get(_ x: Int, _ y: Int) -> UInt8 {
        guard x >= 0, y >= 0, x < width, y < height else { return PixelComposer.clear }
        return pixels[y * width + x]
    }
}

extension PixelPose.Arm {
    /// 对应 PixelArt.arms 的补丁名。
    var patchName: String? {
        switch self {
        case .none: return nil
        case .lift(let both): return both ? "liftBoth" : "lift"
        case .wave(let frame): return "wave\(frame % 2)"
        case .raise: return "raise"
        case .sign: return "sign"
        case .cheer(let frame): return "cheer\(frame % 2)"
        }
    }

    var raisesRight: Bool { self != .none }
    var raisesLeft: Bool {
        switch self {
        case .cheer, .lift(both: true): return true
        default: return false
        }
    }
}
