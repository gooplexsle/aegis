import AppKit
import PetCore

/// Actions and status text shown by the menu-bar entry point and message history.
@MainActor
final class StatusMenu: NSObject {
    static let defaultEmailSender = "1509693283@qq.com"
    static let defaultEmailRecipient = "1509693283@qq.com"
    static let defaultEmailSMTPHost = "smtp.qq.com"
    static let defaultEmailSMTPPort = 465
    static let defaultEmailSMTPUsesSSL = true

    enum MenuBarAction: Equatable {
        case showMessageHistory
        case showContextMenu
    }

    enum NotificationTestAction: String, Equatable {
        case error
        case completion
        case mixedPair
        case burst
        case clear
        case refreshAuthorization
        case openNotificationSettings
    }

    // The legacy settings panel still uses these commands as its callback type.
    enum Action {
        case mock(PetState), toggleTour, toolTap, backdate(TimeInterval)
        case secondSessionWaiting, secondSessionEnd, toggleHUD, toggleClickThrough, scale(CGFloat), openSettings
        case togglePet, quit
    }

    static let notificationTestActions: [(title: String, action: NotificationTestAction)] = [
        ("发送错误通知", .error),
        ("发送完成通知", .completion),
        ("发送错误和完成通知", .mixedPair),
        ("连续发送 4 条通知", .burst),
        ("清除测试通知", .clear),
        ("重新检查通知授权", .refreshAuthorization),
        ("打开系统通知设置…", .openNotificationSettings)
    ]

    private(set) var listenerStatus = "正在启动本地监听…"
    private(set) var notificationStatus = "正在检查授权…"
    private(set) var isEmailPushEnabled = false
    private(set) var emailPushStatus = "未启用"
    var onStatusChange: ((String, String) -> Void)?
    var onNotificationTest: ((NotificationTestAction) -> Void)?
    var onEmailEnabledChange: ((Bool) -> Void)?
    var onEmailSettings: (() -> Void)?
    var onQuit: (() -> Void)?

    private let menu = NSMenu()
    private let listenerStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let notificationStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let emailPushItem = NSMenuItem(title: "邮件推送", action: #selector(toggleEmailPush(_:)), keyEquivalent: "")
    private let emailPushStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    static func menuBarAction(for eventType: NSEvent.EventType?,
                              modifiers: NSEvent.ModifierFlags = []) -> MenuBarAction {
        if eventType == .rightMouseDown || eventType == .rightMouseUp {
            return .showContextMenu
        }
        if modifiers.contains(.control), eventType == .leftMouseDown || eventType == .leftMouseUp {
            return .showContextMenu
        }
        return .showMessageHistory
    }

    func build() -> NSMenu {
        guard menu.items.isEmpty else { return menu }
        menu.autoenablesItems = false
        listenerStatusItem.title = listenerStatus
        listenerStatusItem.isEnabled = false
        menu.addItem(listenerStatusItem)
        menu.addItem(.separator())

        let notificationTests = NSMenu()
        notificationStatusItem.title = "系统通知：\(notificationStatus)"
        notificationStatusItem.isEnabled = false
        notificationTests.addItem(notificationStatusItem)
        notificationTests.addItem(.separator())
        for entry in Self.notificationTestActions {
            if entry.action == .clear || entry.action == .refreshAuthorization {
                notificationTests.addItem(.separator())
            }
            let item = NSMenuItem(title: entry.title, action: #selector(runNotificationTest(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.action.rawValue
            notificationTests.addItem(item)
        }

        let notificationTestItem = NSMenuItem(title: "通知测试", action: nil, keyEquivalent: "")
        notificationTestItem.submenu = notificationTests
        menu.addItem(notificationTestItem)
        menu.addItem(.separator())

        emailPushItem.target = self
        emailPushItem.state = isEmailPushEnabled ? .on : .off
        menu.addItem(emailPushItem)

        emailPushStatusItem.title = "邮件状态：\(emailPushStatus)"
        emailPushStatusItem.isEnabled = false
        menu.addItem(emailPushStatusItem)

        let emailSettingsItem = NSMenuItem(title: "配置邮件推送…", action: #selector(openEmailSettings), keyEquivalent: "")
        emailSettingsItem.target = self
        menu.addItem(emailSettingsItem)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出 Aegis", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    func setListenerStatus(_ text: String) {
        listenerStatus = text
        listenerStatusItem.title = text
        onStatusChange?(listenerStatus, notificationStatus)
    }

    func setNotificationStatus(_ text: String) {
        notificationStatus = text
        notificationStatusItem.title = "系统通知：\(text)"
        onStatusChange?(listenerStatus, notificationStatus)
    }

    func setEmailPushEnabled(_ enabled: Bool) {
        isEmailPushEnabled = enabled
        emailPushItem.state = enabled ? .on : .off
    }

    func setEmailPushStatus(_ text: String) {
        emailPushStatus = text
        emailPushStatusItem.title = "邮件状态：\(text)"
    }

    @objc private func runNotificationTest(_ sender: NSMenuItem) {
        guard let rawAction = sender.representedObject as? String,
              let action = NotificationTestAction(rawValue: rawAction) else { return }
        onNotificationTest?(action)
    }

    @objc private func toggleEmailPush(_ sender: NSMenuItem) {
        let enabled = sender.state != .on
        setEmailPushEnabled(enabled)
        onEmailEnabledChange?(enabled)
    }

    @objc private func openEmailSettings() {
        onEmailSettings?()
    }

    @objc private func quitApp() {
        onQuit?()
    }
}
