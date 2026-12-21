import AppKit
import XCTest
import PetCore
@testable import PetUI

@MainActor
final class StatusMenuTests: XCTestCase {
    func testMenuKeepsEmailControlsWithoutDeliveryMethodChoices() throws {
        let statusMenu = StatusMenu()
        let menu = statusMenu.build()
        let titles = menu.items.map(\.title)

        XCTAssertTrue(titles.contains("邮件推送"))
        XCTAssertTrue(titles.contains("邮件状态：未启用"))
        XCTAssertNotNil(menu.items.first { $0.title == "配置邮件推送…" })
        XCTAssertFalse(titles.contains("邮件发送方式"))
        XCTAssertFalse(titles.contains("QQ SMTP"))
        XCTAssertFalse(titles.contains("macOS 邮件 App"))
    }

    func testEmailPushStartsOffWithQQDefaults() throws {
        let statusMenu = StatusMenu()
        XCTAssertFalse(statusMenu.isEmailPushEnabled)
        XCTAssertEqual(statusMenu.emailPushStatus, "未启用")
        XCTAssertEqual(StatusMenu.defaultEmailSender, "1509693283@qq.com")
        XCTAssertEqual(StatusMenu.defaultEmailRecipient, "1509693283@qq.com")
        XCTAssertEqual(StatusMenu.defaultEmailSMTPHost, "smtp.qq.com")
        XCTAssertEqual(StatusMenu.defaultEmailSMTPPort, 465)
        XCTAssertTrue(StatusMenu.defaultEmailSMTPUsesSSL)

        let menu = statusMenu.build()
        let emailItem = try XCTUnwrap(menu.items.first { $0.title == "邮件推送" })
        XCTAssertEqual(emailItem.state, .off)
    }

    func testEmailPushToggleUpdatesCheckmarkAndCallsBackTwice() throws {
        _ = NSApplication.shared
        let statusMenu = StatusMenu()
        let menu = statusMenu.build()
        let emailItem = try XCTUnwrap(menu.items.first { $0.title == "邮件推送" })
        var values: [Bool] = []
        statusMenu.onEmailEnabledChange = { values.append($0) }

        XCTAssertTrue(NSApp.sendAction(emailItem.action!, to: emailItem.target, from: emailItem))
        XCTAssertTrue(statusMenu.isEmailPushEnabled)
        XCTAssertEqual(emailItem.state, .on)
        XCTAssertTrue(NSApp.sendAction(emailItem.action!, to: emailItem.target, from: emailItem))
        XCTAssertFalse(statusMenu.isEmailPushEnabled)
        XCTAssertEqual(emailItem.state, .off)
        XCTAssertEqual(values, [true, false])
    }

    func testEmailSettingsMenuItemCallsBack() throws {
        _ = NSApplication.shared
        let statusMenu = StatusMenu()
        let menu = statusMenu.build()
        let settingsItem = try XCTUnwrap(menu.items.first { $0.title == "配置邮件推送…" })
        var calls = 0
        statusMenu.onEmailSettings = { calls += 1 }

        XCTAssertTrue(NSApp.sendAction(settingsItem.action!, to: settingsItem.target, from: settingsItem))
        XCTAssertEqual(calls, 1)
    }

    func testEmailStatusUpdatesExistingMenuItemAndBuildIsIdempotent() throws {
        let statusMenu = StatusMenu()
        let menu = statusMenu.build()
        statusMenu.setEmailPushStatus("等待填写授权码")
        let statusItem = try XCTUnwrap(menu.items.first { $0.title.hasPrefix("邮件状态：") })
        XCTAssertEqual(statusItem.title, "邮件状态：等待填写授权码")

        statusMenu.setEmailPushEnabled(true)
        statusMenu.setEmailPushStatus("已启用")
        let rebuilt = statusMenu.build()
        XCTAssertTrue(rebuilt === menu)
        XCTAssertEqual(rebuilt.items.filter { $0.title == "邮件推送" }.count, 1)
        XCTAssertEqual(rebuilt.items.filter { $0.title == "配置邮件推送…" }.count, 1)
        XCTAssertEqual(rebuilt.items.first { $0.title.hasPrefix("邮件状态：") }?.title, "邮件状态：已启用")
        XCTAssertEqual(rebuilt.items.first { $0.title == "邮件推送" }?.state, .on)
    }

    func testMenuBarPrimaryAndAccessibilityActionsOpenMessageHistory() {
        XCTAssertEqual(StatusMenu.menuBarAction(for: .leftMouseUp), .showMessageHistory)
        XCTAssertEqual(StatusMenu.menuBarAction(for: .leftMouseDown), .showMessageHistory)
        XCTAssertEqual(StatusMenu.menuBarAction(for: .leftMouseUp, modifiers: [.command]), .showMessageHistory)
        XCTAssertEqual(StatusMenu.menuBarAction(for: .keyDown, modifiers: [.control]), .showMessageHistory)
        XCTAssertEqual(StatusMenu.menuBarAction(for: nil), .showMessageHistory)
        XCTAssertEqual(StatusMenu.menuBarAction(for: nil, modifiers: [.control]), .showMessageHistory)
    }

    func testMenuBarSecondaryClickAndControlClickOpenContextMenu() {
        XCTAssertEqual(StatusMenu.menuBarAction(for: .rightMouseUp), .showContextMenu)
        XCTAssertEqual(StatusMenu.menuBarAction(for: .rightMouseDown), .showContextMenu)
        XCTAssertEqual(StatusMenu.menuBarAction(for: .leftMouseUp, modifiers: [.control]), .showContextMenu)
        XCTAssertEqual(StatusMenu.menuBarAction(for: .leftMouseDown, modifiers: [.control]), .showContextMenu)
        XCTAssertEqual(StatusMenu.menuBarAction(for: .leftMouseUp, modifiers: [.control, .shift]), .showContextMenu)
    }

    func testBuildingMenuRepeatedlyReusesItemsAndRetainsUpdatedStatuses() throws {
        let statusMenu = StatusMenu()
        statusMenu.setListenerStatus("本地监听已连接")
        statusMenu.setNotificationStatus("已允许，横幅已开启")
        let firstMenu = statusMenu.build()
        let firstTitles = firstMenu.items.map(\.title)
        let notificationMenu = try XCTUnwrap(firstMenu.items.first { $0.title == "通知测试" }?.submenu)
        let notificationTitles = notificationMenu.items.map(\.title)

        let rebuiltMenu = statusMenu.build()

        XCTAssertTrue(rebuiltMenu === firstMenu)
        XCTAssertEqual(rebuiltMenu.items.map(\.title), firstTitles)
        XCTAssertEqual(notificationMenu.items.map(\.title), notificationTitles)
        XCTAssertEqual(firstMenu.items.first?.title, "本地监听已连接")
        XCTAssertEqual(notificationMenu.items.first?.title, "系统通知：已允许，横幅已开启")
        XCTAssertEqual(firstMenu.items.filter { $0.title == "通知测试" }.count, 1)
        XCTAssertEqual(firstMenu.items.filter { $0.title == "退出 Aegis" }.count, 1)

        statusMenu.setListenerStatus("本地监听正在重连")
        statusMenu.setNotificationStatus("未授权")
        XCTAssertEqual(firstMenu.items.first?.title, "本地监听正在重连")
        XCTAssertEqual(notificationMenu.items.first?.title, "系统通知：未授权")
    }

    func testSelectingBurstMenuItemInvokesTheNotificationTestHandler() throws {
        _ = NSApplication.shared
        let statusMenu = StatusMenu()
        let menu = statusMenu.build()
        let notificationMenu = try XCTUnwrap(menu.items.first { $0.title == "通知测试" }?.submenu)
        let burstItem = try XCTUnwrap(notificationMenu.items.first { $0.title == "连续发送 4 条通知" })
        var selectedAction: StatusMenu.NotificationTestAction?
        statusMenu.onNotificationTest = { selectedAction = $0 }

        let invoked = NSApp.sendAction(burstItem.action!, to: burstItem.target, from: burstItem)

        XCTAssertTrue(invoked)
        XCTAssertEqual(selectedAction, .burst)
    }

    func testNotificationTestActionsRemainAvailableFromHistoryOverflowMenu() {
        XCTAssertEqual(StatusMenu.notificationTestActions.map(\.title), [
            "发送错误通知",
            "发送完成通知",
            "发送错误和完成通知",
            "连续发送 4 条通知",
            "清除测试通知",
            "重新检查通知授权",
            "打开系统通知设置…"
        ])
        XCTAssertEqual(StatusMenu.notificationTestActions.map(\.action), [
            .error, .completion, .mixedPair, .burst, .clear, .refreshAuthorization, .openNotificationSettings
        ])
    }

    func testStatusChangesAreForwardedToTheVisibleHistoryPanel() {
        let statusMenu = StatusMenu()
        var received: (String, String)?
        statusMenu.onStatusChange = { listener, notifications in
            received = (listener, notifications)
        }

        statusMenu.setListenerStatus("监听中")
        XCTAssertEqual(received?.0, "监听中")
        XCTAssertEqual(received?.1, "正在检查授权…")

        statusMenu.setNotificationStatus("已允许，横幅已开启")
        XCTAssertEqual(received?.0, "监听中")
        XCTAssertEqual(received?.1, "已允许，横幅已开启")
    }

    func testMenuBarNotificationCountTitleShowsOnlyPositiveCounts() {
        XCTAssertEqual(AppController.menuBarNotificationCountTitle(0), "")
        XCTAssertEqual(AppController.menuBarNotificationCountTitle(-1), "")
        XCTAssertEqual(AppController.menuBarNotificationCountTitle(1), "1")
        XCTAssertEqual(AppController.menuBarNotificationCountTitle(12), "12")
    }
}
