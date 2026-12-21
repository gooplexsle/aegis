import Foundation
import PetCore

extension EmailConfiguration {
    static var defaultQQ: EmailConfiguration {
        EmailConfiguration(isEnabled: false,
                           smtpHost: "smtp.qq.com",
                           smtpPort: 465,
                           security: .tls,
                           username: "1509693283@qq.com",
                           senderAddress: "1509693283@qq.com",
                           recipientAddress: "1509693283@qq.com")
    }
}

@MainActor
final class EmailPushCoordinator {
    private static let maxRememberedMessageIDs = 256

    private(set) var configuration: EmailConfiguration
    private(set) var isEnabled: Bool
    private(set) var statusText: String
    var onStatusChange: ((String) -> Void)?

    private let sender: any EmailSending
    private let credentialStore: any EmailCredentialStore
    private var sentMessageIDs: [String] = []
    private var sentMessageIDSet: Set<String> = []
    private var inFlightMessageIDs: Set<String> = []
    private var deliveryTasks: [String: Task<Void, Never>] = [:]
    private var lastDeliveryTask: Task<Void, Never>?

    init(configuration: EmailConfiguration = .defaultQQ,
         sender: (any EmailSending)? = nil,
         credentialStore: any EmailCredentialStore = KeychainEmailCredentialStore()) {
        self.configuration = configuration
        self.isEnabled = configuration.isEnabled
        self.statusText = configuration.isEnabled ? "邮件推送已开启" : "邮件推送已关闭"
        self.sender = sender ?? SMTPMailSender()
        self.credentialStore = credentialStore
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled else {
            configuration.isEnabled = false
            isEnabled = false
            cancelDeliveries()
            publish("邮件推送已关闭")
            return
        }

        do {
            var candidate = configuration
            candidate.isEnabled = true
            configuration = try candidate.validated()
            isEnabled = true
            publish("邮件推送已开启")
        } catch {
            isEnabled = false
            configuration.isEnabled = false
            publish(error.localizedDescription)
        }
    }

    func send(for event: PetMessageEvent) {
        guard isEnabled else { return }
        enqueue(EmailMessage(event: event))
    }

    func sendTest() {
        guard isEnabled else {
            publish("请先开启邮件推送")
            return
        }
        enqueue(EmailMessage.test())
    }

    func update(configuration newConfiguration: EmailConfiguration) throws {
        let normalized = try newConfiguration.validated()
        if normalized != configuration { cancelDeliveries() }
        configuration = normalized
        isEnabled = normalized.isEnabled
        publish(normalized.isEnabled ? "邮件推送已开启" : "邮件推送已关闭")
    }

    func removeCredentials() throws {
        try credentialStore.removePassword(for: configuration)
        configuration.isEnabled = false
        isEnabled = false
        cancelDeliveries()
        publish("邮件授权码已移除")
    }

    func cancelAndWait() async {
        let tasks = Array(deliveryTasks.values)
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
        deliveryTasks.removeAll()
        inFlightMessageIDs.removeAll()
        lastDeliveryTask = nil
    }

    func waitUntilIdle() async {
        while !deliveryTasks.isEmpty {
            let tasks = Array(deliveryTasks.values)
            for task in tasks { await task.value }
        }
    }

    private func enqueue(_ message: EmailMessage) {
        guard isEnabled,
              !sentMessageIDSet.contains(message.id),
              inFlightMessageIDs.insert(message.id).inserted else { return }
        let previous = lastDeliveryTask
        let sender = self.sender
        let credentialStore = self.credentialStore
        let configuration = self.configuration
        let taskID = UUID().uuidString
        let task = Task { @MainActor [weak self] in
            _ = await previous?.result
            guard let self else { return }
            defer {
                self.inFlightMessageIDs.remove(message.id)
                self.deliveryTasks.removeValue(forKey: taskID)
            }
            guard !Task.isCancelled, self.isEnabled else { return }
            do {
                guard let password = try credentialStore.password(for: configuration), !password.isEmpty else {
                    self.publish("邮件授权码未配置")
                    return
                }
                try await sender.send(message, configuration: configuration, credential: password)
                guard !Task.isCancelled else { return }
                self.rememberSent(message.id)
                self.publish("邮件已发送：\(message.subject)")
            } catch is CancellationError {
                return
            } catch {
                self.publish("邮件发送失败：\(error.localizedDescription)")
            }
        }
        deliveryTasks[taskID] = task
        lastDeliveryTask = task
    }

    private func rememberSent(_ id: String) {
        guard sentMessageIDSet.insert(id).inserted else { return }
        sentMessageIDs.append(id)
        if sentMessageIDs.count > Self.maxRememberedMessageIDs {
            let expired = sentMessageIDs.removeFirst()
            sentMessageIDSet.remove(expired)
        }
    }

    private func cancelDeliveries() {
        deliveryTasks.values.forEach { $0.cancel() }
    }

    private func publish(_ text: String) {
        statusText = text
        onStatusChange?(text)
    }
}
