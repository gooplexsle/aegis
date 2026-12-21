import AppKit
import PetCore
import UniformTypeIdentifiers

/// `PetX --snapshot <dir>` exports the mascot and message history review snapshots.
@MainActor
enum SnapshotExporter {
    private static let historySize = CGSize(width: 412, height: 520)

    static func run(directory: String) -> Int32 {
        let dir = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        do {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try exportLegacyPetSheet(to: dir)
            try exportAppearancePetSheets(to: dir)
            try exportHistoryPanels(to: dir)
            print("snapshots → \(dir.path)")
            return 0
        } catch {
            FileHandle.standardError.write(Data("Snapshot export failed: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private static func exportLegacyPetSheet(to dir: URL) throws {
        var images: [(String, CGImage)] = []
        for (name, snapshot) in cases() {
            let renderer = RendererFactory.make()
            renderer.setContentsScale(2)
            renderer.apply(snapshot)
            guard let image = render(renderer.rootLayer, size: renderer.preferredCanvasSize) else {
                throw ExportError.render
            }
            try write(image, to: dir.appendingPathComponent("pet-\(name).png"))
            images.append((name, image))
        }
        guard let sheet = contactSheet(images) else { throw ExportError.render }
        try write(sheet, to: dir.appendingPathComponent("pet-sheet.png"))
    }

    private static func exportAppearancePetSheets(to dir: URL) throws {
        let scenarios = displayScenarios()
        for (theme, appearance) in appearances() {
            var images: [(String, CGImage)] = []
            for (name, snapshot) in scenarios {
                let renderer = RendererFactory.make()
                renderer.setContentsScale(2)
                renderer.setAppearance(appearance)
                renderer.apply(snapshot)
                guard let image = render(renderer.rootLayer, size: renderer.preferredCanvasSize) else {
                    throw ExportError.render
                }
                try write(image, to: dir.appendingPathComponent("pet-\(theme)-\(name).png"))
                images.append((name, image))
            }
            guard let sheet = contactSheet(images) else { throw ExportError.render }
            try write(sheet, to: dir.appendingPathComponent("pet-\(theme)-sheet.png"))
        }
    }

    private static func exportHistoryPanels(to dir: URL) throws {
        let records = historyRecords()
        let completions = [CompletionHistoryRecord(sessionID: "codex:cli", project: "CLI Monitor",
                                                   completedAt: Date(timeIntervalSince1970: 1_765_799_960))]
        let emptySize = CGSize(width: historySize.width, height: 220)

        for (theme, appearance) in appearances() {
            let historyView = MessageHistoryPopoverController.snapshotView(errors: records, completions: completions,
                                                                           size: historySize)
            guard let historyImage = capture(historyView, size: historySize, appearance: appearance) else {
                throw ExportError.render
            }
            try write(historyImage, to: dir.appendingPathComponent("history-\(theme).png"))

            let emptyView = MessageHistoryPopoverController.snapshotView(errors: [], size: emptySize)
            guard let emptyImage = capture(emptyView, size: emptySize, appearance: appearance) else {
                throw ExportError.render
            }
            try write(emptyImage, to: dir.appendingPathComponent("history-empty-\(theme).png"))
        }
    }

    private static func appearances() -> [(String, NSAppearance)] {
        [
            ("light", NSAppearance(named: .aqua)!),
            ("dark", NSAppearance(named: .darkAqua)!)
        ]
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
        session.cwd = "/Projects/长项目名称展示场景"
        session.pendingErrorMessage = "The model request failed because the upstream provider did not respond before the timeout."
        let longError = PetSnapshot(state: .error, stateSince: now, primary: session,
                                    sessions: [session], toolPulse: 0, notice: nil)
        return [("idle", idle), ("error", error), ("long-error", longError)]
    }

    private static func displayScenarios() -> [(String, PetSnapshot)] {
        let errorCases = cases().filter { $0.1.state == .error }
        let now = Date(timeIntervalSince1970: 1_765_800_000)
        let multipleErrors = [
            failedSession("codex:petx", project: "PetX", message: "provider timeout", now: now),
            failedSession("codex:api", project: "API service", message: "connection reset", now: now),
            failedSession("codex:docs", project: "Documentation", message: "write failed", now: now),
            failedSession("codex:cli", project: "CLI monitor", message: "model endpoint timed out", now: now),
            failedSession("codex:storage", project: "Storage", message: "database connection lost", now: now)
        ]
        let multipleErrorSnapshot = PetSnapshot(state: .error, stateSince: now,
                                                primary: multipleErrors[0], sessions: multipleErrors,
                                                toolPulse: 0, notice: nil)
        var completed = SessionInfo(id: "codex:aegis-completed", cwd: "/Projects/Aegis", now: now)
        completed.state = .done
        completed.lastCompletedTurnAt = completed.stateSince
        let completion = PetSnapshot(state: .done, stateSince: completed.stateSince, primary: completed,
                                     sessions: [completed], toolPulse: 0, notice: nil)
        var longCompleted = completed
        longCompleted.cwd = "/Projects/长项目名称展示场景"
        let longCompletion = PetSnapshot(state: .done, stateSince: now, primary: longCompleted,
                                         sessions: [longCompleted], toolPulse: 0, notice: nil)
        var secondCompleted = completed
        secondCompleted.id = "codex:aegis-completed-2"
        secondCompleted.cwd = "/Projects/Second completion"
        secondCompleted.lastCompletedTurnAt = now.addingTimeInterval(1)
        var thirdCompleted = secondCompleted
        thirdCompleted.id = "codex:aegis-completed-3"
        thirdCompleted.cwd = "/Projects/Third completion"
        thirdCompleted.lastCompletedTurnAt = now.addingTimeInterval(2)
        let multipleCompletions = PetSnapshot(state: .done, stateSince: now, primary: completed,
                                              sessions: [completed, secondCompleted, thirdCompleted],
                                              toolPulse: 0, notice: nil)
        return errorCases + [("multiple-errors", multipleErrorSnapshot),
                             ("completion", completion), ("long-completion", longCompletion),
                             ("multiple-completions", multipleCompletions)]
    }

    private static func failedSession(_ id: String, project: String, message: String, now: Date) -> SessionInfo {
        var session = SessionInfo(id: id, cwd: "/Projects/\(project)", now: now)
        session.state = .error
        session.hasPendingError = true
        session.pendingErrorID = UUID()
        session.pendingErrorMessage = message
        return session
    }

    private static func historyRecords() -> [PetErrorRecord] {
        let now = Date(timeIntervalSince1970: 1_765_800_000)
        let longMessage = String(repeating:
            "上游模型请求超时，连接在等待响应时中断。请检查网络代理、模型服务状态和本地端口设置；如果重试仍然失败，请从 Codex 错误日志中查看完整请求详情。 ",
            count: 5)
        return [
            PetErrorRecord(
                id: UUID(uuidString: "6EF99E7E-73EC-4D96-A966-2E6410BC7D0A")!,
                sessionID: "codex:aegis-main-error",
                project: "Aegis",
                source: .mainAgent,
                message: "读取 Codex 会话失败：本地代理 7890 端口没有响应，请确认代理服务正在运行。",
                occurredAt: now
            ),
            PetErrorRecord(
                id: UUID(uuidString: "C03E838C-AB44-40B9-A626-D1D00510B21E")!,
                sessionID: "codex:aegis-long-main-error",
                project: "终端监控与多代理并发稳定性验证的长项目名称示例",
                source: .mainAgent,
                message: longMessage,
                occurredAt: now.addingTimeInterval(-74)
            ),
            PetErrorRecord(
                id: UUID(uuidString: "3D4BD2DD-9FF7-4AF9-B4C9-56B42E397348")!,
                sessionID: "codex:aegis-worker-error",
                project: "Aegis Hook Integration",
                source: .mainAgent,
                message: "写入 hook 配置时权限被拒绝，未能更新 ~/.codex/config.toml。",
                occurredAt: now.addingTimeInterval(-193)
            )
        ]
    }

    private static func render(_ layer: CALayer, size: CGSize, scale: CGFloat = 2) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)
        return ctx.makeImage()
    }

    /// Attaches the real SwiftUI host to a hidden off-screen window before asking
    /// AppKit to rasterize it. This gives adaptive SwiftUI colors the requested
    /// appearance while keeping the review window out of the user's workspace.
    private static func capture(_ view: NSView, size: CGSize, appearance: NSAppearance,
                                scale: CGFloat = 2) -> CGImage? {
        let window = NSWindow(
            contentRect: CGRect(x: -20_000, y: -20_000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = true
        window.backgroundColor = appearance.name == .darkAqua
            ? NSColor(calibratedWhite: 0.10, alpha: 1)
            : NSColor(calibratedWhite: 0.98, alpha: 1)
        window.appearance = appearance
        window.setFrame(CGRect(x: -20_000, y: -20_000, width: size.width, height: size.height), display: false)
        view.appearance = appearance
        view.frame = CGRect(origin: .zero, size: size)
        window.contentView = view
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()

        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * scale),
            pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        bitmap.size = size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = bitmap.cgImage
        window.orderOut(nil)
        window.contentView = nil
        return image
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
