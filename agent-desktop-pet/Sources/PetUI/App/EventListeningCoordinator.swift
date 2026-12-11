import Foundation
import PetCore

/// Owns the local receiver, hook installation and supplemental Codex monitor.
/// AppKit only observes its status; session and presentation state stay elsewhere.
@MainActor
final class EventListeningCoordinator {
    struct Status: Equatable {
        let text: String
        let isError: Bool
    }

    struct Receiver {
        let start: @MainActor (UInt16) async throws -> UInt16
        let stop: @MainActor () -> Void
    }

    struct Monitor {
        let start: @MainActor () async -> Void
        let stop: @MainActor () async -> Void
    }

    /// Small handles keep lifecycle tests away from real sockets, hooks and databases.
    struct Dependencies {
        let loadConfig: @MainActor () throws -> AppConfig
        let saveConfig: @MainActor (AppConfig) throws -> Void
        let installHooks: @MainActor (AppConfig) throws -> Void
        let makeReceiver: @MainActor (String, @escaping @Sendable (PetEvent) -> Void) -> Receiver
        let makeMonitor: @MainActor (@escaping @Sendable (PetEvent) -> Void,
                                     @escaping @Sendable (String?) -> Void) -> Monitor
        let sendEvent: @Sendable (PetEvent) -> Void
        let publishNotice: @MainActor (String?) async -> Void

        static func live(paths: PetPaths, pipe: EventPipe, store: StateStore) -> Self {
            Self(
                loadConfig: { try AppConfig.loadOrCreate(paths: paths) },
                saveConfig: { try $0.save(paths: paths) },
                installHooks: { _ = try CodexHookInstaller(paths: paths).install(config: $0) },
                makeReceiver: { token, onEvent in
                    let decoder = PetEventDecoder()
                    let receiver = EventReceiver(token: token) { request in
                        for event in decoder.decode(request) { onEvent(event) }
                    }
                    return Receiver(start: { try await receiver.start(preferred: $0) },
                                    stop: { receiver.stop() })
                },
                makeMonitor: { onEvent, onIssue in
                    let monitor = CodexErrorMonitor(codexHome: paths.codexHome,
                                                    onEvent: onEvent, onIssue: onIssue)
                    return Monitor(start: { await monitor.start() }, stop: { await monitor.stop() })
                },
                sendEvent: { pipe.send($0) },
                publishNotice: { await store.setNotice($0) }
            )
        }
    }

    private let dependencies: Dependencies
    private let onStatus: (Status) -> Void
    private var didStart = false
    private var isStopping = false
    private var receiver: Receiver?
    private var monitor: Monitor?
    private var monitorID: UUID?
    private var startupTask: Task<Void, Never>?
    private var monitorStartupTask: Task<Void, Never>?
    private var noticeUpdateTask: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?
    private var receiverReady = false
    private var configurationIssue: String?
    private var receiverIssue: String?
    private var hookIssue: String?
    private var monitorIssue: String?

    init(dependencies: Dependencies, onStatus: @escaping (Status) -> Void) {
        self.dependencies = dependencies
        self.onStatus = onStatus
    }

    /// A coordinator represents one application run and starts at most once.
    func start() {
        guard !didStart, !isStopping else { return }
        didStart = true
        startMonitor()
        onStatus(Status(text: "正在启动本地事件接收器…", isError: false))

        do {
            let config = try dependencies.loadConfig()
            let receiver = dependencies.makeReceiver(config.token, dependencies.sendEvent)
            self.receiver = receiver
            startupTask = Task { [weak self] in
                guard self?.isStopping == false else { return }
                do {
                    let port = try await receiver.start(config.port)
                    guard let self, !self.isStopping else {
                        // A backend that finishes despite cancellation must still be closed.
                        receiver.stop()
                        return
                    }
                    self.receiverReady = true
                    self.receiverIssue = nil
                    var boundConfig = config
                    boundConfig.port = port
                    try self.dependencies.saveConfig(boundConfig)
                    do {
                        try self.dependencies.installHooks(boundConfig)
                        self.hookIssue = nil
                    } catch {
                        self.hookIssue = "Codex hook 配置失败：\(error.localizedDescription)"
                    }
                    self.updateStatus()
                } catch {
                    guard let self, !self.isStopping else { return }
                    self.receiverIssue = "本地监听启动失败：\(error.localizedDescription)"
                    self.updateStatus()
                }
            }
        } catch {
            configurationIssue = "无法读取监听配置：\(error.localizedDescription)"
            updateStatus()
        }
    }

    /// Close entry points first, then join startup and notice work before returning.
    /// Repeated callers await the same teardown instead of stopping resources again.
    func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        isStopping = true
        monitorID = nil
        receiver?.stop()
        startupTask?.cancel()
        let startup = startupTask
        let monitorStartup = monitorStartupTask
        let noticeUpdates = noticeUpdateTask
        let monitor = self.monitor
        self.monitor = nil

        let shutdown = Task {
            await startup?.value
            await monitorStartup?.value
            await monitor?.stop()
            await noticeUpdates?.value
        }
        shutdownTask = shutdown
        await shutdown.value
    }

    private func startMonitor() {
        let id = UUID()
        monitorID = id
        let monitor = dependencies.makeMonitor(
            { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self, self.monitorID == id, !self.isStopping else { return }
                    self.dependencies.sendEvent(event)
                }
            },
            { [weak self] issue in
                Task { @MainActor [weak self] in
                    guard let self, self.monitorID == id, !self.isStopping else { return }
                    self.monitorIssue = issue
                    self.updateStatus()
                }
            }
        )
        self.monitor = monitor
        monitorStartupTask = Task { [weak self] in
            guard let self, self.monitorID == id, !self.isStopping else { return }
            await monitor.start()
        }
    }

    private func updateStatus() {
        guard !isStopping else { return }
        let issues = [configurationIssue, receiverIssue, hookIssue, monitorIssue].compactMap { $0 }
        let notice = issues.isEmpty ? nil : issues.joined(separator: "；")
        onStatus(Status(text: notice ?? (receiverReady ? "正在监听 Codex / Magpie" : "正在启动本地事件接收器…"),
                        isError: notice != nil))

        // StateStore is an actor. Serialize these hops so an older clear cannot
        // overtake a newer issue, and discard queued updates once shutdown starts.
        let previous = noticeUpdateTask
        noticeUpdateTask = Task { [weak self] in
            await previous?.value
            guard let self, !self.isStopping else { return }
            await self.dependencies.publishNotice(notice)
        }
    }
}
