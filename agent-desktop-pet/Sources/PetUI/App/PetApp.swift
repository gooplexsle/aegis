import AppKit

/// `PetX` starts the app; `PetX --snapshot <dir>` exports the mascot and message history previews.
public enum PetApp {
    @MainActor
    public static func run() {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--snapshot") {
            let dir = args.indices.contains(index + 1) ? args[index + 1] : "snapshots"
            exit(SnapshotExporter.run(directory: dir))
        }
        if args.contains("--export-raise") {
            FileHandle.standardError.write(Data("--export-raise is unavailable for the static mascot. Use --snapshot <dir>.\n".utf8))
            exit(2)
        }
        let app = NSApplication.shared
        let controller = AppController()
        app.delegate = controller
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(controller) { app.run() }
    }
}
