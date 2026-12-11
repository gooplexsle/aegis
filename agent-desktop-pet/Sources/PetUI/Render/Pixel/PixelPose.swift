/// 像素角色一帧的"部件组合"。只要组合不变，合成结果就不变（按它做缓存键）。
/// 坐标单位是底图像素，y 轴向下（与 PixelArt.rows 一致）。
struct PixelPose: Hashable {
    enum Eyes: Hashable { case open, closed, sleepy, happy, dizzy }
    enum Mouth: Hashable { case base, flat, smallO, open, frown, wavy }
    enum Arm: Hashable {
        case none
        /// 抬到一半（进入举手类状态的头 0.1s，做出"抬起来"的过程）。
        case lift(both: Bool)
        /// 右手举起挥动（帧 0/1）。
        case wave(Int)
        /// 右手举起不动（等输入）。
        case raise
        /// 右手举牌（打盹）。
        case sign
        /// 双手举起欢呼（帧 0/1）。
        case cheer(Int)
    }
    enum Tint: Hashable { case normal, error, offline }
    enum Prop: Hashable {
        /// 感叹号：个数、上下浮动、是否红色。
        case bang(count: Int, dy: Int, red: Bool)
        case question(dy: Int)
        /// 三个 Z 依次上飘，phase 0..<12。
        case zzz(phase: Int, left: Bool)
        /// 思考的三个点，亮起 count 个。
        case dots(count: Int)
        /// 齿轮，frame 0..<8 为旋转角。
        case gear(frame: Int)
        /// 飘出的代码字符：glyph 0="0" 1="1" 2="<" 3="/"。
        case bit(glyph: Int, x: Int, y: Int)
        /// 闪光：phase 0..<8。
        case sparkles(phase: Int)
        /// 汗滴下滑：dy 0..<6。
        case sweat(dy: Int)
        case cross
    }

    var bodyDY = 0
    var headDX = 0
    var headDY = 0
    var eyes: Eyes = .open
    var gazeX = 0
    var gazeY = 0
    var mouth: Mouth = .base
    var leftHandDY = 0
    var rightHandDY = 0
    var arm: Arm = .none
    var props: [Prop] = []
    var tint: Tint = .normal
}
