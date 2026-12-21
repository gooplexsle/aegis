import AppKit
import PetCore
import SwiftUI

struct EmailSettingsDraft: Equatable {
    var senderAddress: String
    var recipientAddress: String

    init(configuration: EmailConfiguration) {
        senderAddress = configuration.senderAddress
        recipientAddress = configuration.recipientAddress
    }

    init(senderAddress: String, recipientAddress: String) {
        self.senderAddress = senderAddress
        self.recipientAddress = recipientAddress
    }

    func configuration(basedOn original: EmailConfiguration, enabled: Bool) throws -> EmailConfiguration {
        var configuration = original
        configuration.isEnabled = enabled
        configuration.senderAddress = senderAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        configuration.username = configuration.senderAddress
        configuration.recipientAddress = recipientAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        return try configuration.validated()
    }
}

@MainActor
final class EmailSettingsWindowController {
    private let credentialStore: any EmailCredentialStore
    private let onSave: (EmailConfiguration) throws -> Void
    private let onTest: () -> Void
    private let model = EmailSettingsViewModel()
    private var window: NSWindow?
    private var configuration = EmailConfiguration()

    init(configuration: EmailConfiguration,
         credentialStore: any EmailCredentialStore = KeychainEmailCredentialStore(),
         onSave: @escaping (EmailConfiguration) throws -> Void,
         onTest: @escaping () -> Void) {
        self.configuration = configuration
        self.credentialStore = credentialStore
        self.onSave = onSave
        self.onTest = onTest
        model.set(configuration: configuration)
    }

    func show(configuration: EmailConfiguration) {
        self.configuration = configuration
        model.set(configuration: configuration)
        if window == nil { makeWindow() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func updateStatus(_ text: String) {
        model.statusText = text
    }

    private func makeWindow() {
        let view = EmailSettingsView(model: model,
                                     onSave: { [weak self] in self?.save(sendTest: false) },
                                     onTest: { [weak self] in self?.save(sendTest: true) },
                                     onClose: { [weak self] in self?.window?.orderOut(nil) })
        let host = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: host)
        window.title = "Aegis 邮件推送"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
    }

    private func save(sendTest: Bool) {
        do {
            let updatedConfiguration = try model.draft.configuration(
                basedOn: configuration,
                enabled: sendTest ? true : configuration.isEnabled
            )
            let enteredCredential = model.credential.trimmingCharacters(in: .whitespacesAndNewlines)
            if !enteredCredential.isEmpty {
                try credentialStore.setPassword(enteredCredential, for: updatedConfiguration)
            } else if try credentialStore.password(for: updatedConfiguration)?.isEmpty != false {
                throw EmailSettingsError.missingCredential
            }

            try onSave(updatedConfiguration)
            model.statusText = sendTest ? "设置已保存，正在发送测试邮件…" : "设置已保存"
            window?.orderOut(nil)
            if sendTest { onTest() }
        } catch {
            model.errorText = error.localizedDescription
        }
    }
}

enum EmailSettingsError: Error, LocalizedError, Equatable {
    case missingCredential

    var errorDescription: String? {
        switch self {
        case .missingCredential:
            return "请输入 QQ 邮箱授权码，或先为该发件邮箱保存过授权码。"
        }
    }
}

@MainActor
final class EmailSettingsViewModel: ObservableObject {
    @Published var senderAddress = ""
    @Published var recipientAddress = ""
    @Published var credential = ""
    @Published var statusText = ""
    @Published var errorText = ""
    private(set) var draft = EmailSettingsDraft(configuration: EmailConfiguration())

    func set(configuration: EmailConfiguration) {
        draft = EmailSettingsDraft(configuration: configuration)
        senderAddress = draft.senderAddress
        recipientAddress = draft.recipientAddress
        credential = ""
        statusText = ""
        errorText = ""
    }

    func syncDraft() {
        draft = EmailSettingsDraft(senderAddress: senderAddress,
                                   recipientAddress: recipientAddress)
    }
}

private struct EmailSettingsView: View {
    @ObservedObject var model: EmailSettingsViewModel
    let onSave: () -> Void
    let onTest: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("邮件推送")
                .font(.title2.weight(.semibold))

            Text("错误和任务完成后，Aegis 会通过 QQ SMTP 发送邮件。授权码只保存到 macOS 钥匙串，不会写入配置文件。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Group {
                LabeledContent("发件邮箱") {
                    TextField("1509693283@qq.com", text: $model.senderAddress)
                        .textFieldStyle(.roundedBorder)
                }
                LabeledContent("收件邮箱") {
                    TextField("1509693283@qq.com", text: $model.recipientAddress)
                        .textFieldStyle(.roundedBorder)
                }
                LabeledContent("QQ 授权码") {
                    SecureField("留空以复用已保存授权码", text: $model.credential)
                        .textFieldStyle(.roundedBorder)
                }
            }

            Text("服务器 smtp.qq.com · 端口 465 · SSL。请在 QQ 邮箱设置中开启 SMTP，并使用生成的授权码。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !model.errorText.isEmpty {
                Text(model.errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.statusText.isEmpty {
                Text(model.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("取消", action: onClose)
                Spacer()
                Button("保存", action: {
                    model.syncDraft()
                    onSave()
                })
                Button("保存并发送测试邮件", action: {
                    model.syncDraft()
                    onTest()
                })
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 560)
    }
}
