import AppKit

/// 可执行入口调用：`PetX` 启动桌宠；`PetX --snapshot <dir>` 离屏导出各状态 PNG 后退出；
/// `PetX --export-raise <dir>` 导出举手类动作帧图。
public enum PetApp {
    @MainActor
    public static func run() {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--snapshot") {
            let dir = args.indices.contains(index + 1) ? args[index + 1] : "snapshots"
            exit(SnapshotExporter.run(directory: dir))
        }
        // `PetX --export-raise <dir> [--scale 4]`：导出举手类动作的透明帧图。
        if let index = args.firstIndex(of: "--export-raise") {
            let dir = args.indices.contains(index + 1) ? args[index + 1] : "raise-frames"
            let scale = args.firstIndex(of: "--scale").flatMap { args.indices.contains($0 + 1) ? Int(args[$0 + 1]) : nil } ?? 4
            exit(RaiseExporter.run(directory: dir, scale: max(1, min(scale, 16))))
        }
        let app = NSApplication.shared
        let controller = AppController()
        app.delegate = controller
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(controller) { app.run() }
    }
}
