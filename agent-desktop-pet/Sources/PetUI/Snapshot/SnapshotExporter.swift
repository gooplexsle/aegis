import AppKit
import PetCore
import UniformTypeIdentifiers

/// `PetX --snapshot <dir>` exports the static mascot and representative error bubbles.
@MainActor
enum SnapshotExporter {
    static func run(directory: String) -> Int32 {
        let dir = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var images: [(String, CGImage)] = []
            for (name, snapshot) in cases() {
                let renderer = RendererFactory.make()
                renderer.setContentsScale(2)
                renderer.apply(snapshot)
                guard let image = render(renderer.rootLayer) else { throw ExportError.render }
                try write(image, to: dir.appendingPathComponent("pet-\(name).png"))
                images.append((name, image))
            }
            guard let sheet = contactSheet(images) else { throw ExportError.render }
            try write(sheet, to: dir.appendingPathComponent("pet-sheet.png"))
            print("snapshots → \(dir.path)")
            return 0
        } catch {
            FileHandle.standardError.write(Data("Snapshot export failed: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private static func cases() -> [(String, PetSnapshot)] {
        let now = Date(timeIntervalSince1970: 1_000)
        var session = SessionInfo(id: "codex:019560e7-7a95-7ac1-a77c-38f856de0d58", cwd: "/Projects/PetX", now: now)
        let idle = PetSnapshot(state: .idle, stateSince: now, primary: session,
                               sessions: [session], toolPulse: 0, notice: nil)
        session.state = .error
        session.hasPendingError = true
        session.pendingErrorID = UUID()
        session.pendingErrorMessage = "请求失败：服务暂时不可用，请稍后重试。"
        let error = PetSnapshot(state: .error, stateSince: now, primary: session,
                                sessions: [session], toolPulse: 0, notice: nil)
        session.cwd = "/Projects/长项目名称用于检查气泡项目行截断和布局边界"
        session.pendingErrorMessage = "The model request failed because the upstream provider did not respond before the timeout."
        let longError = PetSnapshot(state: .error, stateSince: now, primary: session,
                                    sessions: [session], toolPulse: 0, notice: nil)
        var subagentSession = session
        subagentSession.cwd = "/Projects/PetX-Subagent"
        subagentSession.pendingErrorSource = .subagent
        subagentSession.pendingErrorAgentID = "agent-demo"
        subagentSession.pendingErrorAgentType = "worker"
        subagentSession.pendingErrorMessage = "The subagent could not complete this requested operation."
        let subagentError = PetSnapshot(state: .error, stateSince: now, primary: subagentSession,
                                        sessions: [subagentSession], toolPulse: 0, notice: nil)
        return [("idle", idle), ("error", error), ("long-error", longError),
                ("subagent-error", subagentError)]
    }

    private static func render(_ layer: CALayer, scale: CGFloat = 2) -> CGImage? {
        let size = Canvas.size
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)
        return ctx.makeImage()
    }

    private static func contactSheet(_ images: [(String, CGImage)]) -> CGImage? {
        let cell = CGSize(width: 520, height: 580)
        guard let ctx = CGContext(data: nil, width: Int(cell.width) * images.count, height: Int(cell.height),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        for (index, (name, image)) in images.enumerated() {
            let x = CGFloat(index) * cell.width
            ctx.draw(image, in: CGRect(x: x, y: 0, width: 520, height: 520))
            let label = NSAttributedString(string: name, attributes: [.font: NSFont.boldSystemFont(ofSize: 24)])
            let line = CTLineCreateWithAttributedString(label)
            ctx.textPosition = CGPoint(x: x + 16, y: 548)
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage()
    }

    private static func write(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ExportError.write(url.lastPathComponent)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw ExportError.write(url.lastPathComponent) }
    }

    private enum ExportError: LocalizedError {
        case render
        case write(String)

        var errorDescription: String? {
            switch self {
            case .render: return "Could not create the image context."
            case .write(let filename): return "Could not write \(filename)."
            }
        }
    }
}
