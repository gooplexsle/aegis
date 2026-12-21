import AppKit
import PetCore

/// Runs the Codex listener and connects the menu-bar entry point to message history.
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let pipe = EventPipe()
    private let store = StateStore(errorHistoryURL: PetPaths.standard.errorHistory,
                                   completionHistoryURL: PetPaths.standard.completionHistory)
    private let contextMenu = StatusMenu()
    private let systemNotifications = MacOSNotificationCenter()
    private let ghosttyActivator = GhosttyActivator()
    private let emailSettingsStore = EmailSettingsStore()
    private lazy var emailPush = EmailPushCoordinator(configuration: Self.savedEmailConfiguration())
    private lazy var emailSettingsWindow = EmailSettingsWindowController(
        configuration: emailPush.configuration,
        credentialStore: KeychainEmailCredentialStore(),
        onSave: { [weak self] configuration in
            try self?.saveEmailConfiguration(configuration)
        },
        onTest: { [weak self] in
            self?.emailPush.sendTest()
        }
    )
    private var menuBarStatusItem: NSStatusItem?
    private var menuBarNotificationCount = 0

    private var isTerminating = false
    private var terminationTask: Task<Void, Never>?
    private var latestSnapshot = PetSnapshot.initial

    private lazy var messageHistoryPopover = MessageHistoryPopoverController { [weak self] errorIDs, completionIDs in
        self?.deleteMessages(errorIDs: errorIDs, completionIDs: completionIDs)
    }

    private lazy var eventListening = EventListeningCoordinator(
        dependencies: .live(paths: .standard, pipe: pipe, store: store)
    ) { [weak self] status in
        self?.contextMenu.setListenerStatus(status.text)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        systemNotifications.onErrorSelected = { [weak self] sessionID, errorID, surfaceID in
            self?.handleSystemErrorSelection(sessionID: sessionID, errorID: errorID,
                                             ghosttySurfaceID: surfaceID)
        }
        systemNotifications.onCompletionSelected = { [weak self] sessionID, completedAt, surfaceID in
            self?.handleSystemCompletionSelection(sessionID: sessionID, completedAt: completedAt,
                                                  ghosttySurfaceID: surfaceID)
        }
        systemNotifications.onAuthorizationStatusChange = { [weak self] status in
            self?.contextMenu.setNotificationStatus(status)
        }
        systemNotifications.onDeliveredNotificationCountChange = { [weak self] count in
            self?.updateMenuBarNotificationCount(count)
        }
        emailPush.onStatusChange = { [weak self] status in
            self?.contextMenu.setEmailPushStatus(status)
            self?.emailSettingsWindow.updateStatus(status)
        }
        contextMenu.setEmailPushEnabled(emailPush.isEnabled)
        contextMenu.setEmailPushStatus(emailPush.statusText)
        contextMenu.onEmailEnabledChange = { [weak self] enabled in
            self?.setEmailPushEnabled(enabled)
        }
        contextMenu.onEmailSettings = { [weak self] in
            self?.showEmailSettings()
        }
        contextMenu.onQuit = { NSApp.terminate(nil) }

        buildMenuBarStatusItem()
        reconcileEmailCredentialState()
        systemNotifications.prepare()
        Task { [store, pipe] in await store.consume(pipe) }
        Task { [weak self, store] in
            for await event in store.messageEvents { self?.postSystemNotification(for: event) }
        }
        Task { [weak self, store] in
            for await snapshot in store.snapshots { self?.didReceive(snapshot) }
        }
        eventListening.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        let shutdown = prepareForTermination()
        Task {
            await shutdown.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) { _ = prepareForTermination() }

    private func prepareForTermination() -> Task<Void, Never> {
        if let terminationTask { return terminationTask }
        isTerminating = true
        messageHistoryPopover.close()
        let listening = eventListening
        let email = emailPush
        let shutdown = Task {
            await email.cancelAndWait()
            await listening.shutdown()
        }
        terminationTask = shutdown
        return shutdown
    }

    private func buildMenuBarStatusItem() {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            let icon = NSImage(named: NSImage.applicationIconName)
                ?? Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
                    .flatMap(NSImage.init(contentsOf:))
            icon?.size = NSSize(width: 18, height: 18)
            button.image = icon
            button.imagePosition = .imageLeading
            button.title = Self.menuBarNotificationCountTitle(menuBarNotificationCount)
            button.toolTip = "Aegis · 消息记录"
            button.setAccessibilityLabel(accessibilityLabel(for: menuBarNotificationCount))
            button.target = self
            button.action = #selector(menuBarButtonClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem.menu = nil
        menuBarStatusItem = statusItem
    }

    @objc private func menuBarButtonClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        switch StatusMenu.menuBarAction(for: event?.type, modifiers: event?.modifierFlags ?? []) {
        case .showContextMenu:
            guard let event else { return }
            NSMenu.popUpContextMenu(contextMenu.build(), with: event, for: sender)
        case .showMessageHistory:
            let wasVisible = messageHistoryPopover.isVisible
            messageHistoryPopover.toggle(anchor: sender, anchorRect: sender.bounds)
            if !wasVisible { acknowledgeFocusedError() }
        }
    }

    private func updateMenuBarNotificationCount(_ count: Int) {
        menuBarNotificationCount = max(0, count)
        guard let button = menuBarStatusItem?.button else { return }
        button.title = Self.menuBarNotificationCountTitle(menuBarNotificationCount)
        button.setAccessibilityLabel(accessibilityLabel(for: menuBarNotificationCount))
    }

    private func accessibilityLabel(for count: Int) -> String {
        count == 0 ? "Aegis，消息记录" : "Aegis，消息记录，\(count) 条通知"
    }

    static func menuBarNotificationCountTitle(_ count: Int) -> String {
        let count = max(0, count)
        return count == 0 ? "" : String(count)
    }

    private func didReceive(_ snapshot: PetSnapshot) {
        guard !isTerminating else { return }
        updateSystemNotifications(from: latestSnapshot, to: snapshot)
        latestSnapshot = snapshot
        messageHistoryPopover.update(errors: snapshot.errorRecords, completions: snapshot.completionRecords)
    }

    private func deleteMessages(errorIDs: Set<UUID>, completionIDs: Set<UUID>) {
        for id in errorIDs { systemNotifications.removeError(errorID: id) }
        for record in latestSnapshot.completionRecords where completionIDs.contains(record.id) {
            systemNotifications.removeCompletion(sessionID: record.sessionID, completedAt: record.completedAt)
        }
        Task { [store] in
            await store.deleteMessages(errorIDs: errorIDs, completionIDs: completionIDs)
        }
    }

    private func updateSystemNotifications(from previous: PetSnapshot, to current: PetSnapshot) {
        for errorID in Self.errorNotificationRemovals(from: previous, to: current) {
            systemNotifications.removeError(errorID: errorID)
        }
    }

    private func postSystemNotification(for event: PetMessageEvent) {
        guard !isTerminating else { return }
        emailPush.send(for: event)
        switch event {
        case .error(let session, let errorID):
            systemNotifications.postError(for: session, errorID: errorID)
        case .completion(let session, let completedAt):
            systemNotifications.postCompletion(for: session, completedAt: completedAt)
        }
    }

    private func runNotificationTest(_ action: StatusMenu.NotificationTestAction) {
        let now = Date()
        switch action {
        case .error:
            postTestError(number: 1, at: now)
        case .completion:
            postTestCompletion(number: 1, at: now)
        case .mixedPair:
            postTestError(number: 1, at: now)
            postTestCompletion(number: 1, at: now.addingTimeInterval(0.001))
        case .burst:
            for number in 1...4 {
                let sentAt = now.addingTimeInterval(Double(number) / 1_000)
                if number.isMultiple(of: 2) {
                    postTestError(number: number, at: sentAt)
                } else {
                    postTestCompletion(number: number, at: sentAt)
                }
            }
        case .clear:
            systemNotifications.clearTestNotifications()
        case .refreshAuthorization:
            systemNotifications.prepare()
        case .openNotificationSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func postTestError(number: Int, at date: Date) {
        let session = testSession(kind: "error", number: number, at: date)
        let errorID = UUID()
        var failedSession = session
        failedSession.state = .error
        failedSession.hasPendingError = true
        failedSession.pendingErrorID = errorID
        failedSession.pendingErrorMessage = "第 \(number) 条测试错误通知。点击查看消息记录。"
        systemNotifications.postTestError(for: failedSession, errorID: errorID)
    }

    private func postTestCompletion(number: Int, at date: Date) {
        var completedSession = testSession(kind: "completion", number: number, at: date)
        completedSession.state = .done
        completedSession.lastCompletedTurnAt = date
        systemNotifications.postTestCompletion(for: completedSession, completedAt: date)
    }

    private func testSession(kind: String, number: Int, at date: Date) -> SessionInfo {
        SessionInfo(id: "aegis:test:\(kind):\(UUID().uuidString)",
                    cwd: "/Aegis-Test/\(kind)-\(number)", now: date)
    }

    static func errorNotificationRemovals(from previous: PetSnapshot, to current: PetSnapshot) -> [UUID] {
        let currentErrorIDs = Set(current.sessions.compactMap { session in
            Self.isPendingMainAgentError(session) ? session.pendingErrorID : nil
        })
        var removals: [UUID] = []
        for session in previous.sessions where Self.isPendingMainAgentError(session) {
            if let errorID = session.pendingErrorID, !currentErrorIDs.contains(errorID) {
                removals.append(errorID)
            }
        }
        return removals
    }

    private func showMessageHistoryFromNotification() {
        guard let button = menuBarStatusItem?.button else { return }
        NSApp.activate(ignoringOtherApps: true)
        messageHistoryPopover.show(anchor: button, anchorRect: button.bounds)
    }

    private static func savedEmailConfiguration() -> EmailConfiguration {
        (try? EmailSettingsStore().load()) ?? EmailConfiguration.defaultQQ
    }

    private func persistEmailEnabledState() {
        var configuration = emailPush.configuration
        configuration.isEnabled = emailPush.isEnabled
        try? emailSettingsStore.save(configuration)
    }

    private func reconcileEmailCredentialState() {
        guard emailPush.isEnabled else { return }
        do {
            let credential = try KeychainEmailCredentialStore().password(for: emailPush.configuration)
            if credential?.isEmpty != false {
                emailPush.setEnabled(false)
                contextMenu.setEmailPushStatus("未配置 QQ 授权码")
                persistEmailEnabledState()
            }
        } catch {
            emailPush.setEnabled(false)
            contextMenu.setEmailPushStatus("钥匙串不可用")
            persistEmailEnabledState()
        }
    }

    private func setEmailPushEnabled(_ enabled: Bool) {
        guard enabled else {
            emailPush.setEnabled(false)
            contextMenu.setEmailPushEnabled(false)
            persistEmailEnabledState()
            return
        }

        do {
            let credential = try KeychainEmailCredentialStore().password(for: emailPush.configuration)
            guard credential?.isEmpty == false else {
                contextMenu.setEmailPushEnabled(false)
                contextMenu.setEmailPushStatus("未配置 QQ 授权码")
                showEmailSettings()
                return
            }
            emailPush.setEnabled(true)
            contextMenu.setEmailPushEnabled(emailPush.isEnabled)
            persistEmailEnabledState()
        } catch {
            contextMenu.setEmailPushEnabled(false)
            contextMenu.setEmailPushStatus("钥匙串不可用")
            showEmailSettings()
        }
    }

    private func showEmailSettings() {
        emailSettingsWindow.show(configuration: emailPush.configuration)
    }

    private func saveEmailConfiguration(_ configuration: EmailConfiguration) throws {
        try emailSettingsStore.save(configuration)
        try emailPush.update(configuration: configuration)
        contextMenu.setEmailPushEnabled(emailPush.isEnabled)
        contextMenu.setEmailPushStatus(emailPush.statusText)
        persistEmailEnabledState()
    }

    private func handleSystemErrorSelection(sessionID: String, errorID: UUID, ghosttySurfaceID: String?) {
        if !ghosttyActivator.focus(surfaceID: ghosttySurfaceID) {
            showMessageHistoryFromNotification()
        }
        systemNotifications.removeError(errorID: errorID)
        Task { [store] in await store.acknowledgeError(sessionID: sessionID, errorID: errorID) }
    }

    private func handleSystemCompletionSelection(sessionID: String, completedAt: Date, ghosttySurfaceID: String?) {
        if !ghosttyActivator.focus(surfaceID: ghosttySurfaceID) {
            showMessageHistoryFromNotification()
        }
        systemNotifications.removeCompletion(sessionID: sessionID, completedAt: completedAt)
    }

    private func acknowledgeFocusedError() {
        guard let session = Self.focusedPendingError(in: latestSnapshot),
              let errorID = session.pendingErrorID else { return }
        systemNotifications.removeError(errorID: errorID)
        Task { [store] in await store.acknowledgeError(sessionID: session.id, errorID: errorID) }
    }

    static func focusedPendingError(in snapshot: PetSnapshot) -> SessionInfo? {
        if let primary = snapshot.primary, isPendingMainAgentError(primary) { return primary }
        return snapshot.sessions.last(where: isPendingMainAgentError)
    }

    private static func isPendingMainAgentError(_ session: SessionInfo) -> Bool {
        session.hasPendingError && session.pendingErrorSource == .mainAgent
    }
}
