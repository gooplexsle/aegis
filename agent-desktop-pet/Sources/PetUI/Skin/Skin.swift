import AppKit

/// 十六进制颜色，manifest.json 里写 "#RRGGBB" 或 "#RRGGBBAA"。
struct HexColor: Codable, Equatable {
    var r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat

    init(_ hex: String) {
        var value: UInt64 = 0
        let text = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        Scanner(string: text).scanHexInt64(&value)
        if text.count == 8 {
            r = CGFloat((value >> 24) & 0xFF) / 255
            g = CGFloat((value >> 16) & 0xFF) / 255
            b = CGFloat((value >> 8) & 0xFF) / 255
            a = CGFloat(value & 0xFF) / 255
        } else {
            r = CGFloat((value >> 16) & 0xFF) / 255
            g = CGFloat((value >> 8) & 0xFF) / 255
            b = CGFloat(value & 0xFF) / 255
            a = 1
        }
    }

    init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255)))
    }

    /// 与灰色混合（error 态"身体变灰"）。
    func cgColor(gray amount: CGFloat = 0, alpha: CGFloat = 1) -> CGColor {
        let luma = 0.3 * r + 0.59 * g + 0.11 * b
        let mix = { (c: CGFloat) in lerp(c, luma * 0.92, amount) }
        return CGColor(srgbRed: mix(r), green: mix(g), blue: mix(b), alpha: a * alpha)
    }

    static func mix(_ lhs: HexColor, _ rhs: HexColor, _ t: CGFloat) -> HexColor {
        var out = lhs
        out.r = lerp(lhs.r, rhs.r, t)
        out.g = lerp(lhs.g, rhs.g, t)
        out.b = lerp(lhs.b, rhs.b, t)
        out.a = lerp(lhs.a, rhs.a, t)
        return out
    }
}

/// 角色配色（气泡、等待光晕）+ 音效。角色本体的像素颜色在 PixelArt 里。
/// 只有一个内置角色：像素程序员。
struct Skin {
    struct Palette {
        var line: HexColor
        var outlineWait: HexColor
        var outlineWaitEnd: HexColor
        var outlineUrgent: HexColor
        var outlineError: HexColor
        var bubble: HexColor
        var bubbleText: HexColor
    }

    var name: String
    var palette: Palette
    /// 状态 → 音效文件名（M3 使用）。
    var sounds: [String: String]

    static let coder = Skin(
        name: "coder",
        palette: Palette(
            line: HexColor("#2B2233"), outlineWait: HexColor("#FFD23F"), outlineWaitEnd: HexColor("#FF8C1A"),
            outlineUrgent: HexColor("#FF3B30"), outlineError: HexColor("#8B1E2D"),
            bubble: HexColor("#FFFFFFF2"), bubbleText: HexColor("#2B2330")),
        sounds: ["waitingApproval": "ding.caf", "done": "pop.caf", "error": "bonk.caf"])
}
