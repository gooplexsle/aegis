import AppKit
import PetCore

/// Right-click menu attached to the floating icon.
@MainActor
final class StatusMenu: NSObject {
    // The legacy settings panel still uses these commands as its callback type.
    enum Action {
        case mock(PetState), toggleTour, toolTap, backdate(TimeInterval)
        case secondSessionWaiting, secondSessionEnd, toggleHUD, toggleClickThrough, scale(CGFloat), openSettings
        case togglePet, quit
    }

    var onQuit: (() -> Void)?

    private let menu = NSMenu()
    private let listenerStatus = NSMenuItem(title: "正在启动本地监听…", action: nil, keyEquivalent: "")

    func build() -> NSMenu {
        menu.autoenablesItems = false
        listenerStatus.isEnabled = false
        menu.addItem(listenerStatus)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出 Aegis", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    func setListenerStatus(_ text: String) {
        listenerStatus.title = text
    }

    @objc private func quitApp() {
        onQuit?()
    }
}
