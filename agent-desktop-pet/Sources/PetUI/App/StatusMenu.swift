import AppKit
import PetCore

/// 菜单栏菜单（M1：mock 控制 + 调试开关）。
@MainActor
final class StatusMenu: NSObject {
    enum Action: Hashable {
        case mock(PetState)
        case toggleTour, toolTap
        case backdate(TimeInterval)
        case secondSessionWaiting, secondSessionEnd
        case toggleHUD, toggleClickThrough
        case scale(CGFloat)
        case openSettings
        case togglePet, quit
    }

    var handler: ((Action) -> Void)?
    private let menu = NSMenu()
    private let header = NSMenuItem(title: "状态：离线", action: nil, keyEquivalent: "")
    private var items: [Action: NSMenuItem] = [:]
    private let scaleSlider = NSSlider(value: 1, minValue: 0.6, maxValue: 1.6, target: nil, action: nil)
    private let scaleLabel = NSTextField(labelWithString: "100%")

    func build(scale: CGFloat) -> NSMenu {
        menu.autoenablesItems = false
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(item("设置与状态测试…", .openSettings, key: ","))
        menu.addItem(.separator())

        let mock = NSMenu()
        for state in PetState.allCases.reversed() {
            mock.addItem(item("\(state.label)（\(state)）", .mock(state)))
        }
        let mockItem = NSMenuItem(title: "Mock 状态", action: nil, keyEquivalent: "")
        mockItem.submenu = mock
        menu.addItem(mockItem)
        menu.addItem(item("自动轮播全部状态", .toggleTour))
        menu.addItem(item("模拟一次工具调用（敲键盘）", .toolTap))
        menu.addItem(item("模拟已等待 35s（着急）", .backdate(35)))
        menu.addItem(item("模拟已等待 125s（举牌打盹）", .backdate(125)))
        menu.addItem(item("第二个会话：等你确认", .secondSessionWaiting))
        menu.addItem(item("第二个会话：结束", .secondSessionEnd))
        menu.addItem(.separator())

        menu.addItem(item("调试 HUD", .toggleHUD))
        menu.addItem(item("鼠标完全穿透", .toggleClickThrough))

        scaleSlider.isContinuous = true
        scaleSlider.target = self
        scaleSlider.action = #selector(changeScale(_:))
        scaleSlider.setAccessibilityLabel("桌宠大小")
        scaleLabel.alignment = .right
        scaleLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let scaleView = NSView(frame: CGRect(x: 0, y: 0, width: 232, height: 32))
        let sizeTitle = NSTextField(labelWithString: "大小")
        sizeTitle.frame = CGRect(x: 12, y: 8, width: 32, height: 16)
        scaleSlider.frame = CGRect(x: 45, y: 4, width: 136, height: 24)
        scaleLabel.frame = CGRect(x: 184, y: 8, width: 38, height: 16)
        scaleView.addSubview(sizeTitle)
        scaleView.addSubview(scaleSlider)
        scaleView.addSubview(scaleLabel)
        let sizeItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        sizeItem.view = scaleView
        menu.addItem(sizeItem)
        setScale(scale)
        menu.addItem(item("显示 / 隐藏宠物", .togglePet))
        menu.addItem(.separator())
        menu.addItem(item("退出 PetX", .quit, key: "q"))
        return menu
    }

    func update(state: PetState, sessions: Int) {
        header.title = "状态：\(state.label)" + (sessions > 1 ? "（\(sessions) 个会话）" : "")
    }

    func setChecked(_ action: Action, _ on: Bool) {
        items[action]?.state = on ? .on : .off
    }

    func setScale(_ value: CGFloat) {
        scaleSlider.doubleValue = Double(value)
        scaleLabel.stringValue = String(format: "%.0f%%", value * 100)
    }

    @objc private func changeScale(_ sender: NSSlider) {
        handler?(.scale(CGFloat(sender.doubleValue)))
    }

    private func item(_ title: String, _ action: Action, key: String = "") -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: #selector(fire(_:)), keyEquivalent: key)
        entry.target = self
        entry.representedObject = action
        items[action] = entry
        return entry
    }

    @objc private func fire(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? Action else { return }
        handler?(action)
    }
}
