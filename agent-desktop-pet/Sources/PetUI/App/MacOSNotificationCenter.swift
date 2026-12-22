import AppKit
import Foundation
import os
import PetCore
import UserNotifications

private let testNotificationIdentifierPrefix = "aegis.test."

@MainActor
final class MacOSNotificationCenter: NSObject, UNUserNotificationCenterDelegate {
    enum Action: Equatable, Sendable {
        case error(sessionID: String, errorID: UUID, ghosttySurfaceID: String?)
        case completion(sessionID: String, completedAt: Date, ghosttySurfaceID: String?)
    }

    var onErrorSelected: ((String, UUID, String?) -> Void)?
    var onCompletionSelected: ((String, Date, String?) -> Void)?
    var onAuthorizationStatusChange: ((String) -> Void)?
    var onDeliveredNotificationCountChange: ((Int) -> Void)?

    private enum Authorization {
        case allowed
    }

    nonisolated static func foregroundPresentationOptions() -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    private let center: UNUserNotificationCenter
    private let logger = Logger(subsystem: "local.claudepet", category: "notifications")
    private var authorization: Authorization?
    private var pendingRequests: [UNNotificationRequest] = []
    private var testRequestIdentifiers: Set<String> = []
    private var isCheckingAuthorization = false
    private var isRequestingAuthorization = false
    private var isRefreshingDeliveredNotificationCount = false
    private var needsDeliveredNotificationCountRefresh = false
    private var deliveredNotificationCount: Int?
    private var deliveredNotificationRefreshTask: Task<Void, Never>?

    override convenience init() {
        self.init(center: .current())
    }

    init(center: UNUserNotificationCenter) {
        self.center = center
        super.init()
        center.delegate = self
    }

    func postError(for session: SessionInfo, errorID: UUID) {
        submit(Self.errorRequest(for: session, errorID: errorID))
    }

    func postCompletion(for session: SessionInfo, completedAt: Date) {
        submit(Self.completionRequest(for: session, completedAt: completedAt))
    }

    func postTestError(for session: SessionInfo, errorID: UUID) {
        let request = Self.testErrorRequest(for: session, errorID: errorID)
        testRequestIdentifiers.insert(request.identifier)
        submit(request)
    }

    func postTestCompletion(for session: SessionInfo, completedAt: Date) {
        let request = Self.testCompletionRequest(for: session, completedAt: completedAt)
        testRequestIdentifiers.insert(request.identifier)
        submit(request)
    }

    func clearTestNotifications() {
        let pendingIdentifiers = Set(pendingRequests
            .map(\.identifier)
            .filter { $0.hasPrefix(testNotificationIdentifierPrefix) })
        let identifiers = testRequestIdentifiers.union(pendingIdentifiers)
        pendingRequests.removeAll { $0.identifier.hasPrefix(testNotificationIdentifierPrefix) }
        testRequestIdentifiers.removeAll()
        center.removePendingNotificationRequests(withIdentifiers: Array(identifiers))
        center.getDeliveredNotifications { [weak self] notifications in
            let identifiers = notifications.map(\.request.identifier)
                .filter { $0.hasPrefix(testNotificationIdentifierPrefix) }
            Task { @MainActor [weak self] in
                self?.removeDeliveredNotifications(withIdentifiers: identifiers)
            }
        }
    }

    func prepare() {
        onAuthorizationStatusChange?("正在检查授权…")
        refreshDeliveredNotificationCount()
        startDeliveredNotificationCountRefresh()
        checkAuthorization()
    }

    func refreshDeliveredNotificationCount() {
        guard !isRefreshingDeliveredNotificationCount else {
            needsDeliveredNotificationCountRefresh = true
            return
        }
        isRefreshingDeliveredNotificationCount = true
        center.getDeliveredNotifications { [weak self] notifications in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRefreshingDeliveredNotificationCount = false
                let shouldRefreshAgain = self.needsDeliveredNotificationCountRefresh
                self.needsDeliveredNotificationCountRefresh = false
                let count = notifications.count
                if self.deliveredNotificationCount != count {
                    self.deliveredNotificationCount = count
                    self.onDeliveredNotificationCountChange?(count)
                    self.logger.info("Delivered notification count changed to \(count, privacy: .public)")
                }
                if shouldRefreshAgain { self.refreshDeliveredNotificationCount() }
            }
        }
    }

    func removeError(errorID: UUID) {
        remove(identifier: Self.errorIdentifier(errorID))
    }

    func removeCompletion(sessionID: String, completedAt: Date) {
        remove(identifier: Self.completionIdentifier(sessionID: sessionID, completedAt: completedAt))
    }

    static func errorRequest(for session: SessionInfo, errorID: UUID) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Codex 错误 · \(session.project)"
        let message = (session.pendingErrorMessage ?? "打开 Aegis 查看错误详情")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        content.body = message.isEmpty ? "打开 Aegis 查看错误详情" : String(message.prefix(180))
        var userInfo = notificationUserInfo(kind: "error", session: session)
        userInfo["errorID"] = errorID.uuidString
        content.userInfo = userInfo
        return UNNotificationRequest(identifier: errorIdentifier(errorID), content: content, trigger: nil)
    }

    static func completionRequest(for session: SessionInfo, completedAt: Date) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = completionTitle(for: session)
        content.body = "项目 \(session.project) 已完成"
        var userInfo = notificationUserInfo(kind: "completion", session: session)
        userInfo["completedAt"] = completedAt.timeIntervalSince1970
        content.userInfo = userInfo
        return UNNotificationRequest(
            identifier: completionIdentifier(sessionID: session.id, completedAt: completedAt),
            content: content,
            trigger: nil
        )
    }

    private static func completionTitle(for session: SessionInfo) -> String {
        guard let title = session.title.map(oneLineTitle), !title.isEmpty else {
            return "Codex 任务已完成"
        }
        let boundedTitle = String(title.prefix(100))
        let displayTitle = boundedTitle.count < title.count
            ? String(boundedTitle.dropLast()) + "…"
            : boundedTitle
        return displayTitle
    }

    private static func oneLineTitle(_ title: String) -> String {
        title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func testErrorRequest(for session: SessionInfo, errorID: UUID) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Aegis 测试错误 · \(session.project)"
        content.body = session.pendingErrorMessage ?? "这是用于检查系统通知的测试消息。"
        var userInfo = notificationUserInfo(kind: "error", session: session)
        userInfo["errorID"] = errorID.uuidString
        content.userInfo = userInfo
        return UNNotificationRequest(identifier: testErrorIdentifier(errorID), content: content, trigger: nil)
    }

    static func testCompletionRequest(for session: SessionInfo, completedAt: Date) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Aegis 测试完成"
        content.body = "项目 \(session.project) 的测试任务已完成。"
        var userInfo = notificationUserInfo(kind: "completion", session: session)
        userInfo["completedAt"] = completedAt.timeIntervalSince1970
        content.userInfo = userInfo
        return UNNotificationRequest(
            identifier: testCompletionIdentifier(sessionID: session.id, completedAt: completedAt),
            content: content,
            trigger: nil
        )
    }

    static func errorIdentifier(_ errorID: UUID) -> String {
        "aegis.error.\(errorID.uuidString)"
    }

    static func completionIdentifier(sessionID: String, completedAt: Date) -> String {
        let encodedSessionID = Data(sessionID.utf8).base64EncodedString()
        return "aegis.completion.\(encodedSessionID).\(completedAt.timeIntervalSince1970.bitPattern)"
    }

    static func testErrorIdentifier(_ errorID: UUID) -> String {
        "\(testNotificationIdentifierPrefix)error.\(errorID.uuidString)"
    }

    static func testCompletionIdentifier(sessionID: String, completedAt: Date) -> String {
        let encodedSessionID = Data(sessionID.utf8).base64EncodedString()
        return "\(testNotificationIdentifierPrefix)completion.\(encodedSessionID).\(completedAt.timeIntervalSince1970.bitPattern)"
    }

    private static func notificationUserInfo(kind: String, session: SessionInfo) -> [String: Any] {
        var userInfo: [String: Any] = [
            "kind": kind,
            "sessionID": session.id
        ]
        if let surfaceID = session.terminal?.ghosttySurfaceID, !surfaceID.isEmpty {
            userInfo["ghosttySurfaceID"] = surfaceID
        }
        return userInfo
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let identifier = notification.request.identifier
        Task { @MainActor [weak self] in
            guard let self else { return }
            let isApplicationActive = NSApp.isActive
            self.logger.info("Foreground presentation callback for \(identifier, privacy: .private), appActive=\(isApplicationActive, privacy: .public); returning banner and list")
            self.refreshDeliveredNotificationCount()
        }
        completionHandler(Self.foregroundPresentationOptions())
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = Self.action(from: response.notification.request.content.userInfo)
        Task { @MainActor [weak self] in
            guard let self else {
                completionHandler()
                return
            }
            self.removeDeliveredNotifications(withIdentifiers: [response.notification.request.identifier])
            if response.notification.request.identifier.hasPrefix(testNotificationIdentifierPrefix) {
                self.testRequestIdentifiers.remove(response.notification.request.identifier)
            }
            guard response.actionIdentifier != UNNotificationDismissActionIdentifier else {
                completionHandler()
                return
            }
            switch action {
            case .error(let sessionID, let errorID, let ghosttySurfaceID):
                self.onErrorSelected?(sessionID, errorID, ghosttySurfaceID)
            case .completion(let sessionID, let completedAt, let ghosttySurfaceID):
                self.onCompletionSelected?(sessionID, completedAt, ghosttySurfaceID)
            case nil:
                break
            }
            completionHandler()
        }
    }

    nonisolated static func action(from userInfo: [AnyHashable: Any]) -> Action? {
        guard let kind = userInfo["kind"] as? String,
              let sessionID = userInfo["sessionID"] as? String else { return nil }
        switch kind {
        case "error":
            guard let rawID = userInfo["errorID"] as? String, let errorID = UUID(uuidString: rawID) else {
                return nil
            }
            return .error(sessionID: sessionID, errorID: errorID,
                          ghosttySurfaceID: userInfo["ghosttySurfaceID"] as? String)
        case "completion":
            guard let timestamp = userInfo["completedAt"] as? NSNumber else { return nil }
            return .completion(sessionID: sessionID,
                               completedAt: Date(timeIntervalSince1970: timestamp.doubleValue),
                               ghosttySurfaceID: userInfo["ghosttySurfaceID"] as? String)
        default:
            return nil
        }
    }

    private func submit(_ request: UNNotificationRequest) {
        pendingRequests.removeAll { $0.identifier == request.identifier }
        center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
        logger.info("Queued system notification request \(request.identifier, privacy: .private)")
        if case .allowed? = authorization {
            add(request)
            return
        }
        authorization = nil
        pendingRequests.append(request)
        checkAuthorization()
    }

    private func checkAuthorization() {
        guard !isCheckingAuthorization, !isRequestingAuthorization else { return }
        isCheckingAuthorization = true
        center.getNotificationSettings { [weak self] settings in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isCheckingAuthorization = false
                self.logger.info("Notification settings status=\(settings.authorizationStatus.rawValue, privacy: .public), alerts=\(settings.alertSetting.rawValue, privacy: .public), notificationCenter=\(settings.notificationCenterSetting.rawValue, privacy: .public)")
                switch settings.authorizationStatus {
                case .authorized, .provisional:
                    self.authorization = .allowed
                    self.onAuthorizationStatusChange?(settings.alertSetting == .enabled
                        ? "已允许，横幅已开启"
                        : "已允许，横幅已关闭")
                    self.flushPendingRequests()
                case .notDetermined:
                    self.onAuthorizationStatusChange?("尚未决定，正在请求授权…")
                    self.requestAuthorization()
                default:
                    self.authorization = nil
                    self.pendingRequests.removeAll()
                    self.onAuthorizationStatusChange?("未授权，请打开系统通知设置")
                    self.logger.warning("Notification authorization is unavailable (status \(settings.authorizationStatus.rawValue, privacy: .public))")
                }
            }
        }
    }

    private func requestAuthorization() {
        guard !isRequestingAuthorization else { return }
        isRequestingAuthorization = true
        center.requestAuthorization(options: [.alert]) { [weak self] granted, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRequestingAuthorization = false
                self.authorization = granted ? .allowed : nil
                if granted {
                    self.onAuthorizationStatusChange?("已允许，横幅已开启")
                    self.logger.info("Notification authorization granted")
                    self.flushPendingRequests()
                } else {
                    self.pendingRequests.removeAll()
                    self.onAuthorizationStatusChange?("未授权，请打开系统通知设置")
                    if let error {
                        self.logger.error("Notification authorization request failed: \(error.localizedDescription, privacy: .public)")
                    } else {
                        self.logger.warning("Notification authorization was denied")
                    }
                }
            }
        }
    }

    private func flushPendingRequests() {
        let requests = pendingRequests
        pendingRequests.removeAll()
        for request in requests { add(request) }
    }

    private func add(_ request: UNNotificationRequest) {
        let identifier = request.identifier
        center.add(request) { [weak self, logger] error in
            if let error {
                logger.error("Could not add notification \(identifier, privacy: .private): \(error.localizedDescription, privacy: .public)")
            } else {
                logger.info("Notification center accepted request \(identifier, privacy: .private)")
                Task { @MainActor [weak self] in
                    self?.refreshDeliveredNotificationCount()
                }
            }
        }
    }

    private func remove(identifier: String) {
        pendingRequests.removeAll { $0.identifier == identifier }
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    private func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        if !identifiers.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            self?.refreshDeliveredNotificationCount()
        }
    }

    private func startDeliveredNotificationCountRefresh() {
        guard deliveredNotificationRefreshTask == nil else { return }
        deliveredNotificationRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshDeliveredNotificationCount()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }
}
