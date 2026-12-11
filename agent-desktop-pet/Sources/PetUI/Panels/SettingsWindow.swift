import AppKit
import PetCore
import SwiftUI

/// 设置 / 状态测试窗口的数据模型。按钮都转成 StatusMenu.Action，和菜单栏走同一条路径。
@MainActor
final class SettingsModel: ObservableObject {
    struct LogLine: Identifiable {
        let id = UUID()
        let text: String
    }

    @Published var state: PetState = .offline
    @Published var sessions = 0
    @Published var sessionDetails: [SessionInfo] = []
    @Published var visual = ""
    @Published var scale: Double = 1
    @Published var agentStatus = ""
    @Published var agentStatusIsError = false
    @Published var hud = false
    @Published var clickThrough = false
    @Published var touring = false
    @Published var log: [LogLine] = []

    var perform: (StatusMenu.Action) -> Void = { _ in }
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func record(_ snapshot: PetSnapshot) {
        let previousState = state
        let previousSessionCount = sessions
        sessionDetails = snapshot.sessions
        state = snapshot.state
        sessions = snapshot.sessions.count

        guard snapshot.state != previousState || snapshot.sessions.count != previousSessionCount else { return }
        let line = "\(Self.clock.string(from: Date()))  \(previousState.label) → \(snapshot.state.label)"
            + (snapshot.sessions.count > 1 ? "（\(snapshot.sessions.count) 个会话）" : "")
        log.insert(LogLine(text: line), at: 0)
        if log.count > 40 { log.removeLast(log.count - 40) }
    }

    func setAgentStatus(_ text: String, isError: Bool = false) {
        agentStatus = text
        agentStatusIsError = isError
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 8)]
    /// 按"平常看到的顺序"排，而不是优先级顺序。
    private let states: [PetState] = [.idle, .thinking, .streaming, .toolRunning, .retrying, .waitingApproval,
                                      .waitingInput, .done, .error, .offline]

    var body: some View {
        Form {
            Section("外观") {
                HStack {
                    Text("大小")
                    Slider(value: Binding(get: { model.scale }, set: { model.perform(.scale(CGFloat($0))) }),
                           in: 0.6...1.6, step: 0.1)
                    Text(String(format: "%.0f%%", model.scale * 100)).monospacedDigit().frame(width: 44)
                }
            }

            Section("Codex 监听") {
                if !model.agentStatus.isEmpty {
                    Text(model.agentStatus)
                        .font(.caption)
                        .foregroundStyle(model.agentStatusIsError ? Color.red : Color.secondary)
                }
            }

            Section("状态测试") {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                    ForEach(states, id: \.self) { state in
                        if state == model.state {
                            Button(state.label) { model.perform(.mock(state)) }.buttonStyle(.borderedProminent)
                        } else {
                            Button(state.label) { model.perform(.mock(state)) }.buttonStyle(.bordered)
                        }
                    }
                }
                HStack {
                    Button("着急（已等 35s）") { model.perform(.mock(.waitingApproval)); model.perform(.backdate(35)) }
                    Button("举牌打盹（已等 125s）") { model.perform(.mock(.waitingApproval)); model.perform(.backdate(125)) }
                }
                HStack {
                    Button("工具调用（疯狂敲键盘）") { model.perform(.toolTap) }
                    Toggle("自动轮播", isOn: Binding(get: { model.touring }, set: { _ in model.perform(.toggleTour) }))
                }
                HStack {
                    Button("第二个会话：等你确认") { model.perform(.secondSessionWaiting) }
                    Button("第二个会话：结束") { model.perform(.secondSessionEnd) }
                }
            }

            Section("调试") {
                Toggle("调试 HUD（帧率 / CPU / 内存）", isOn: Binding(get: { model.hud }, set: { _ in model.perform(.toggleHUD) }))
                Toggle("鼠标完全穿透", isOn: Binding(get: { model.clickThrough },
                                                 set: { _ in model.perform(.toggleClickThrough) }))
                LabeledContent("当前状态") {
                    Text("\(model.state.label) · \(model.visual)" + (model.sessions > 0 ? " · \(model.sessions) 个会话" : ""))
                        .monospaced()
                }
            }

            Section("最近状态变化") {
                if model.log.isEmpty {
                    Text("暂无").foregroundStyle(.secondary)
                } else {
                    ForEach(model.log) { line in Text(line.text).font(.system(.caption, design: .monospaced)) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 700)
    }
}

/// 宿主窗口。App 是 .accessory（无 Dock 图标），打开时临时激活一下让窗口能拿到焦点。
@MainActor
final class SettingsWindowController {
    private var window: NSWindow?
    let model: SettingsModel

    init(model: SettingsModel) { self.model = model }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(model: model))
            let window = NSWindow(contentViewController: host)
            window.title = "PetX 设置与状态测试"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
