import AppKit

/// OpenAI's official black Blossom mark with white inside its own silhouette.
/// Source: https://openai.com/brand/ and https://cdn.openai.com/brand/openai-logos.zip
/// Original asset: OpenAI-logos/SVGs/OAI_OpenAI-Blossom_Black.svg. Mark belongs to OpenAI.
@MainActor
enum ChatGPTAvatar {
    static let size: CGFloat = 44
    private static let source = blossomPaths()
    private static let sourceBounds = source.outline.boundingBoxOfPath

    static func makeLayer() -> CALayer {
        let root = CALayer()
        root.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        root.anchorPoint = .zero
        root.position = .zero
        root.contentsScale = 2

        let blossom = CAShapeLayer()
        blossom.frame = root.bounds
        blossom.path = hitPath(in: root.bounds)
        blossom.fillColor = CGColor(gray: 0, alpha: 1)
        blossom.contentsScale = 2
        root.addSublayer(blossom)

        // White never reaches the antialiased outer edge, even over solid black.
        let interior = CAShapeLayer()
        interior.frame = root.bounds
        interior.path = transformed(source.interior, into: root.bounds)
        interior.fillColor = CGColor(gray: 1, alpha: 1)
        interior.contentsScale = 2
        root.addSublayer(interior)
        return root
    }

    static func hitPath(in frame: CGRect) -> CGPath {
        transformed(source.outline, into: frame)
    }

    private static func transformed(_ path: CGPath, into frame: CGRect) -> CGPath {
        let scale = min(frame.width, frame.height) * 0.94 / max(sourceBounds.width, sourceBounds.height)
        // SVG uses downward y coordinates; flip uniformly and preserve its transparent background.
        var transform = CGAffineTransform(a: scale, b: 0, c: 0, d: -scale,
                                          tx: frame.midX - sourceBounds.midX * scale,
                                          ty: frame.midY + sourceBounds.midY * scale)
        return path.copy(using: &transform) ?? CGPath(rect: .zero, transform: nil)
    }

    /// The official SVG starts with the silhouette, followed by the seven interior cutouts.
    private static func blossomPaths() -> (outline: CGPath, interior: CGPath) {
        var path = CGMutablePath()
        path.move(to: CGPoint(x: 508.749, y: 317.399))
        path.addCurve(to: CGPoint(x: 485.389, y: 230.282), control1: CGPoint(x: 516.777, y: 287.314), control2: CGPoint(x: 508.991, y: 253.884))
        path.addCurve(to: CGPoint(x: 398.273, y: 206.923), control1: CGPoint(x: 461.788, y: 206.681), control2: CGPoint(x: 428.36, y: 198.895))
        path.addCurve(to: CGPoint(x: 311.148, y: 183.596), control1: CGPoint(x: 376.231, y: 184.928), control2: CGPoint(x: 343.39, y: 174.956))
        path.addCurve(to: CGPoint(x: 247.36, y: 247.361), control1: CGPoint(x: 278.906, y: 192.234), control2: CGPoint(x: 255.45, y: 217.292))
        path.addCurve(to: CGPoint(x: 183.595, y: 311.149), control1: CGPoint(x: 217.291, y: 255.451), control2: CGPoint(x: 192.233, y: 278.91))
        path.addCurve(to: CGPoint(x: 206.924, y: 398.274), control1: CGPoint(x: 174.957, y: 343.391), control2: CGPoint(x: 184.927, y: 376.232))
        path.addCurve(to: CGPoint(x: 230.284, y: 485.391), control1: CGPoint(x: 198.896, y: 428.359), control2: CGPoint(x: 206.683, y: 461.789))
        path.addCurve(to: CGPoint(x: 317.401, y: 508.75), control1: CGPoint(x: 253.885, y: 508.992), control2: CGPoint(x: 287.313, y: 516.779))
        path.addCurve(to: CGPoint(x: 404.525, y: 532.079), control1: CGPoint(x: 339.442, y: 530.745), control2: CGPoint(x: 372.286, y: 540.717))
        path.addCurve(to: CGPoint(x: 468.313, y: 468.315), control1: CGPoint(x: 436.767, y: 523.441), control2: CGPoint(x: 460.223, y: 498.384))
        path.addCurve(to: CGPoint(x: 532.078, y: 404.526), control1: CGPoint(x: 498.383, y: 460.224), control2: CGPoint(x: 523.44, y: 436.766))
        path.addCurve(to: CGPoint(x: 508.749, y: 317.402), control1: CGPoint(x: 540.716, y: 372.285), control2: CGPoint(x: 530.747, y: 339.443))
        path.addLine(to: CGPoint(x: 508.749, y: 317.399))
        path.closeSubpath()
        let outline = path

        path = CGMutablePath()
        path.move(to: CGPoint(x: 470.899, y: 244.776))
        path.addCurve(to: CGPoint(x: 490.687, y: 303.412), control1: CGPoint(x: 486.892, y: 260.77), control2: CGPoint(x: 493.488, y: 282.601))
        path.addLine(to: CGPoint(x: 415.577, y: 260.046))
        path.addCurve(to: CGPoint(x: 405.345, y: 260.046), control1: CGPoint(x: 412.411, y: 258.218), control2: CGPoint(x: 408.509, y: 258.218))
        path.addLine(to: CGPoint(x: 317.401, y: 310.82))
        path.addLine(to: CGPoint(x: 317.401, y: 277.526))
        path.addCurve(to: CGPoint(x: 320.676, y: 271.837), control1: CGPoint(x: 317.401, y: 275.191), control2: CGPoint(x: 318.652, y: 273.005))
        path.addLine(to: CGPoint(x: 387.644, y: 233.174))
        path.addCurve(to: CGPoint(x: 470.901, y: 244.776), control1: CGPoint(x: 414.178, y: 218.353), control2: CGPoint(x: 448.346, y: 222.223))
        path.addLine(to: CGPoint(x: 470.899, y: 244.776))
        path.closeSubpath()
        path.move(to: CGPoint(x: 357.837, y: 311.144))
        path.addLine(to: CGPoint(x: 398.275, y: 334.491))
        path.addLine(to: CGPoint(x: 398.275, y: 381.185))
        path.addLine(to: CGPoint(x: 357.837, y: 404.532))
        path.addLine(to: CGPoint(x: 317.398, y: 381.185))
        path.addLine(to: CGPoint(x: 317.398, y: 334.491))
        path.addLine(to: CGPoint(x: 357.837, y: 311.144))
        path.closeSubpath()
        path.move(to: CGPoint(x: 264.776, y: 269.693))
        path.addCurve(to: CGPoint(x: 316.453, y: 203.393), control1: CGPoint(x: 265.207, y: 239.305), control2: CGPoint(x: 285.644, y: 211.649))
        path.addCurve(to: CGPoint(x: 377.127, y: 215.573), control1: CGPoint(x: 338.3, y: 197.54), control2: CGPoint(x: 360.505, y: 202.744))
        path.addLine(to: CGPoint(x: 302.014, y: 258.937))
        path.addCurve(to: CGPoint(x: 296.898, y: 267.798), control1: CGPoint(x: 298.848, y: 260.764), control2: CGPoint(x: 296.898, y: 264.144))
        path.addLine(to: CGPoint(x: 296.898, y: 369.346))
        path.addLine(to: CGPoint(x: 268.065, y: 352.699))
        path.addCurve(to: CGPoint(x: 264.776, y: 347.017), control1: CGPoint(x: 266.043, y: 351.531), control2: CGPoint(x: 264.776, y: 349.353))
        path.addLine(to: CGPoint(x: 264.776, y: 269.691))
        path.addLine(to: CGPoint(x: 264.776, y: 269.693))
        path.closeSubpath()
        path.move(to: CGPoint(x: 203.391, y: 316.454))
        path.addCurve(to: CGPoint(x: 244.276, y: 269.999), control1: CGPoint(x: 209.244, y: 294.608), control2: CGPoint(x: 224.854, y: 277.978))
        path.addLine(to: CGPoint(x: 244.276, y: 356.73))
        path.addCurve(to: CGPoint(x: 249.392, y: 365.591), control1: CGPoint(x: 244.276, y: 360.384), control2: CGPoint(x: 246.226, y: 363.763))
        path.addLine(to: CGPoint(x: 337.337, y: 416.365))
        path.addLine(to: CGPoint(x: 308.503, y: 433.013))
        path.addCurve(to: CGPoint(x: 301.939, y: 433.02), control1: CGPoint(x: 306.481, y: 434.181), control2: CGPoint(x: 303.961, y: 434.188))
        path.addLine(to: CGPoint(x: 234.971, y: 394.357))
        path.addCurve(to: CGPoint(x: 203.391, y: 316.454), control1: CGPoint(x: 208.868, y: 378.789), control2: CGPoint(x: 195.138, y: 347.261))
        path.closeSubpath()
        path.move(to: CGPoint(x: 244.775, y: 470.9))
        path.addCurve(to: CGPoint(x: 224.986, y: 412.264), control1: CGPoint(x: 228.781, y: 454.906), control2: CGPoint(x: 222.186, y: 433.075))
        path.addLine(to: CGPoint(x: 300.096, y: 455.63))
        path.addCurve(to: CGPoint(x: 310.328, y: 455.63), control1: CGPoint(x: 303.263, y: 457.457), control2: CGPoint(x: 307.164, y: 457.457))
        path.addLine(to: CGPoint(x: 398.273, y: 404.856))
        path.addLine(to: CGPoint(x: 398.273, y: 438.149))
        path.addCurve(to: CGPoint(x: 394.997, y: 443.839), control1: CGPoint(x: 398.273, y: 440.485), control2: CGPoint(x: 397.022, y: 442.671))
        path.addLine(to: CGPoint(x: 328.029, y: 482.502))
        path.addCurve(to: CGPoint(x: 244.772, y: 470.9), control1: CGPoint(x: 301.495, y: 497.322), control2: CGPoint(x: 267.327, y: 493.452))
        path.addLine(to: CGPoint(x: 244.775, y: 470.9))
        path.closeSubpath()
        path.move(to: CGPoint(x: 450.897, y: 445.982))
        path.addCurve(to: CGPoint(x: 399.22, y: 512.283), control1: CGPoint(x: 450.466, y: 476.371), control2: CGPoint(x: 430.029, y: 504.027))
        path.addCurve(to: CGPoint(x: 338.547, y: 500.102), control1: CGPoint(x: 377.373, y: 518.136), control2: CGPoint(x: 355.168, y: 512.932))
        path.addLine(to: CGPoint(x: 413.659, y: 456.738))
        path.addCurve(to: CGPoint(x: 418.775, y: 447.877), control1: CGPoint(x: 416.826, y: 454.911), control2: CGPoint(x: 418.775, y: 451.532))
        path.addLine(to: CGPoint(x: 418.775, y: 346.329))
        path.addLine(to: CGPoint(x: 447.609, y: 362.977))
        path.addCurve(to: CGPoint(x: 450.897, y: 368.659), control1: CGPoint(x: 449.631, y: 364.145), control2: CGPoint(x: 450.897, y: 366.323))
        path.addLine(to: CGPoint(x: 450.897, y: 445.985))
        path.addLine(to: CGPoint(x: 450.897, y: 445.982))
        path.closeSubpath()
        path.move(to: CGPoint(x: 512.282, y: 399.221))
        path.addCurve(to: CGPoint(x: 471.397, y: 445.676), control1: CGPoint(x: 506.429, y: 421.068), control2: CGPoint(x: 490.819, y: 437.697))
        path.addLine(to: CGPoint(x: 471.397, y: 358.946))
        path.addCurve(to: CGPoint(x: 466.281, y: 350.085), control1: CGPoint(x: 471.397, y: 355.292), control2: CGPoint(x: 469.448, y: 351.912))
        path.addLine(to: CGPoint(x: 378.336, y: 299.311))
        path.addLine(to: CGPoint(x: 407.17, y: 282.663))
        path.addCurve(to: CGPoint(x: 413.734, y: 282.655), control1: CGPoint(x: 409.192, y: 281.495), control2: CGPoint(x: 411.712, y: 281.487))
        path.addLine(to: CGPoint(x: 480.702, y: 321.318))
        path.addCurve(to: CGPoint(x: 512.282, y: 399.221), control1: CGPoint(x: 506.805, y: 336.887), control2: CGPoint(x: 520.536, y: 368.415))
        path.closeSubpath()
        return (outline, path)
    }
}
