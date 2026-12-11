import Foundation

/// 道具点阵（'#' = 主色）。全部由代码绘制，描边自动外扩 1px。
enum PixelGlyphs {
    typealias Glyph = [String]

    static let sticker: Glyph = [
        "..#...#.#..",
        ".#....#..#.",
        "#....#....#",
        ".#..#....#.",
        "..#.#...#..",
    ]
    static let bang: Glyph = ["###", "###", "###", "###", "###", "###", "...", "...", "###", "###"]
    static let question: Glyph = [
        ".####.",
        "##..##",
        "....##",
        "...##.",
        "..##..",
        "..##..",
        "......",
        "..##..",
        "..##..",
    ]
    static let bigZ: Glyph = ["######", "....##", "...##.", "..##..", ".##...", "######"]
    static let smallZ: Glyph = ["####", "..#.", ".#..", "####"]
    static let sparkle: Glyph = ["..#..", "..#..", "#####", "..#..", "..#.."]
    static let twinkle: Glyph = [".#.", "###", ".#."]
    static let sweat: Glyph = [".#..", ".##.", "####", "####", ".##."]
    static let cross: Glyph = [
        "##...##",
        "###.###",
        ".#####.",
        "..###..",
        ".#####.",
        "###.###",
        "##...##",
    ]
    static let dot: Glyph = [".##.", "####", "####", ".##."]
    static let bits: [Glyph] = [
        ["###", "#.#", "#.#", "#.#", "###"],
        [".#.", "##.", ".#.", ".#.", "###"],
        ["..#", ".#.", "#..", ".#.", "..#"],
        ["..#", "..#", ".#.", "#..", "#.."],
    ]
    static let signText: Glyph = [
        "###.#..#.###",
        "#.#.#.#....#",
        "#.#.##....##",
        "#.#.#.#.....",
        "###.#..#..#.",
    ]

    /// 盖章：outline 不为 nil 时先画 8 邻域外扩描边。
    static func stamp(_ glyph: Glyph, into canvas: inout Canvas8, x: Int, y: Int, color: UInt8, outline: UInt8?) {
        let rows = glyph.map(Array.init)
        if let outline {
            for (dy, row) in rows.enumerated() {
                for (dx, char) in row.enumerated() where char == "#" {
                    for oy in -1...1 { for ox in -1...1 { canvas.set(x + dx + ox, y + dy + oy, outline) } }
                }
            }
        }
        for (dy, row) in rows.enumerated() {
            for (dx, char) in row.enumerated() where char == "#" { canvas.set(x + dx, y + dy, color) }
        }
    }

    static func draw(_ prop: PixelPose.Prop, into canvas: inout Canvas8, composer: PixelComposer) {
        typealias E = PixelComposer.Extra
        let line = composer.outline
        switch prop {
        case let .bang(count, dy, red):
            let color = red ? E.red.index : E.yellow.index
            for i in 0..<count { stamp(bang, into: &canvas, x: 96 + i * 6, y: 14 + dy - i * 2, color: color, outline: line) }
        case .question(let dy):
            stamp(question, into: &canvas, x: 96, y: 14 + dy, color: E.yellow.index, outline: line)
        case let .zzz(phase, left):
            // 三个 Z 错开相位上飘，越高越大；举牌时飘在左边，避开牌子。
            for i in 0..<3 {
                let p = (phase + i * 4) % 12
                let glyph = p >= 6 ? bigZ : smallZ
                let x = left ? 16 - p - glyph[0].count : 90 + p
                stamp(glyph, into: &canvas, x: x, y: 30 - p * 2, color: E.white.index, outline: line)
            }
        case .dots(let count):
            for i in 0..<min(count, 3) {
                stamp(dot, into: &canvas, x: 86 + i * 7, y: 22 - i * 4, color: E.white.index, outline: line)
            }
        case .gear(let frame):
            drawGear(into: &canvas, cx: 101, cy: 22, rotation: Double(frame) / 8 * (.pi / 3), line: line)
        case let .bit(glyph, x, y):
            stamp(bits[glyph % bits.count], into: &canvas, x: x, y: y,
                  color: glyph % 2 == 0 ? E.codeGreen.index : E.codeBlue.index, outline: line)
        case .sparkles(let phase):
            let spots = [(8, 20), (98, 12), (104, 36), (14, 44), (92, 2), (2, 30)]
            for (i, spot) in spots.enumerated() {
                let on = (phase + i * 3) % 8
                guard on < 5 else { continue }
                stamp(on == 2 ? sparkle : twinkle, into: &canvas, x: spot.0 - (on == 2 ? 1 : 0), y: spot.1 - (on == 2 ? 1 : 0),
                      color: i % 2 == 0 ? E.yellow.index : E.white.index, outline: line)
            }
        case .sweat(let dy):
            stamp(sweat, into: &canvas, x: 82, y: 38 + dy, color: E.sweat.index, outline: line)
        case .cross:
            stamp(cross, into: &canvas, x: 97, y: 14, color: E.red.index, outline: line)
        }
    }

    static func drawGear(into canvas: inout Canvas8, cx: Int, cy: Int, rotation: Double, line: UInt8) {
        func inside(_ x: Int, _ y: Int) -> Bool {
            let dx = Double(x - cx), dy = Double(y - cy)
            let r = hypot(dx, dy)
            if r < 1.6 { return false }
            if r <= 3.6 { return true }
            return r <= 5.2 && cos(6 * (atan2(dy, dx) - rotation)) > 0.45
        }
        for y in (cy - 7)...(cy + 7) {
            for x in (cx - 7)...(cx + 7) where !inside(x, y) {
                let near = (-1...1).contains { oy in (-1...1).contains { ox in inside(x + ox, y + oy) } }
                if near { canvas.set(x, y, line) }
            }
        }
        for y in (cy - 6)...(cy + 6) { for x in (cx - 6)...(cx + 6) where inside(x, y) { canvas.set(x, y, PixelComposer.Extra.gear.index) } }
    }

    /// 举的牌子 "OK?"：木板 + 竖杆，杆底在手心。
    static func drawSign(into canvas: inout Canvas8, composer: PixelComposer, handX: Int, handY: Int) {
        let left = handX - 12, top = handY - 30, w = 24, h = 15
        for y in (top + h)...handY { for x in (handX - 1)...handX { canvas.set(x, y, composer.mouthLine) } }
        for y in top...(top + h) {
            for x in left...(left + w) {
                let edge = y == top || y == top + h || x == left || x == left + w
                canvas.set(x, y, edge ? composer.outline : PixelComposer.Extra.board.index)
            }
        }
        stamp(signText, into: &canvas, x: left + 7, y: top + 5, color: composer.outline, outline: nil)
    }
}
