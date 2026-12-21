import XCTest
import PetCore
@testable import PetUI

@MainActor
final class EmailPushCoordinatorTests: XCTestCase {
    func testDisabledCoordinatorDoesNotSend() async {
        let sender = FakeEmailSender()
        let store = MemoryCredentialStore(password: "auth-code")
        let coordinator = EmailPushCoordinator(sender: sender, credentialStore: store)

        coordinator.send(for: completionEvent())
        await coordinator.cancelAndWait()

        XCTAssertTrue(sender.messages.isEmpty)
    }

    func testEnabledCoordinatorSendsErrorAndCompletion() async throws {
        let sender = FakeEmailSender()
        let store = MemoryCredentialStore(password: "auth-code")
        let coordinator = EmailPushCoordinator(configuration: enabledConfiguration(), sender: sender,
                                               credentialStore: store)

        coordinator.send(for: errorEvent(message: "服务不可用"))
        coordinator.send(for: completionEvent())
        await eventually { sender.messages.count == 2 }
        await coordinator.waitUntilIdle()
        await coordinator.cancelAndWait()

        XCTAssertEqual(sender.messages.count, 2)
        XCTAssertTrue(sender.messages[0].subject.contains("错误"))
        XCTAssertTrue(sender.messages[1].subject.contains("完成"))
    }

    func testDuplicateMessageIsSentOnce() async {
        let sender = FakeEmailSender()
        let store = MemoryCredentialStore(password: "auth-code")
        let coordinator = EmailPushCoordinator(configuration: enabledConfiguration(), sender: sender,
                                               credentialStore: store)
        let event = completionEvent()

        coordinator.send(for: event)
        coordinator.send(for: event)
        await eventually { sender.messages.count == 1 }
        await coordinator.waitUntilIdle()
        await coordinator.cancelAndWait()

        XCTAssertEqual(sender.messages.count, 1)
    }

    func testMissingCredentialPublishesFailureAndTestUsesTestMessage() async {
        let sender = FakeEmailSender()
        let coordinator = EmailPushCoordinator(configuration: enabledConfiguration(), sender: sender,
                                               credentialStore: MemoryCredentialStore(password: nil))
        var statuses: [String] = []
        coordinator.onStatusChange = { statuses.append($0) }

        coordinator.sendTest()
        await eventually { statuses.contains("邮件授权码未配置") }
        await coordinator.waitUntilIdle()
        await coordinator.cancelAndWait()

        XCTAssertTrue(sender.messages.isEmpty)
        XCTAssertTrue(statuses.contains("邮件授权码未配置"))
    }

    func testFailedSenderPublishesFailure() async {
        let sender = FakeEmailSender(error: EmailSendError(message: "服务器拒绝", retryable: false))
        let coordinator = EmailPushCoordinator(configuration: enabledConfiguration(), sender: sender,
                                               credentialStore: MemoryCredentialStore(password: "auth-code"))
        coordinator.send(for: completionEvent())
        await eventually { coordinator.statusText.contains("邮件发送失败") }
        await coordinator.waitUntilIdle()
        await coordinator.cancelAndWait()

        XCTAssertTrue(coordinator.statusText.contains("邮件发送失败"))
        XCTAssertTrue(coordinator.statusText.contains("服务器拒绝"))
    }

    func testTestMessageIsSentThroughTheSameQueue() async {
        let sender = FakeEmailSender()
        let coordinator = EmailPushCoordinator(configuration: enabledConfiguration(), sender: sender,
                                               credentialStore: MemoryCredentialStore(password: "auth-code"))

        coordinator.sendTest()
        await eventually { sender.messages.count == 1 }
        await coordinator.waitUntilIdle()
        await coordinator.cancelAndWait()

        XCTAssertTrue(sender.messages.first?.body.contains("邮件测试") == true)
    }

    func testTurningOffCancelsInFlightAndQueuedMessages() async {
        let sender = CancellableEmailSender()
        let coordinator = EmailPushCoordinator(configuration: enabledConfiguration(), sender: sender,
                                               credentialStore: MemoryCredentialStore(password: "auth-code"))
        coordinator.send(for: errorEvent(message: "服务不可用"))
        await sender.waitForStart()
        coordinator.send(for: completionEvent())

        coordinator.setEnabled(false)
        await coordinator.cancelAndWait()

        let attempts = await sender.attempts
        let cancellations = await sender.cancellations
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(cancellations, 1)
        XCTAssertEqual(coordinator.statusText, "邮件推送已关闭")
    }

    func testCancelAndWaitCancelsTheTransportTask() async {
        let sender = CancellableEmailSender()
        let coordinator = EmailPushCoordinator(configuration: enabledConfiguration(), sender: sender,
                                               credentialStore: MemoryCredentialStore(password: "auth-code"))
        coordinator.send(for: completionEvent())
        await sender.waitForStart()

        await coordinator.cancelAndWait()

        let cancellations = await sender.cancellations
        XCTAssertEqual(cancellations, 1)
    }

    private func eventually(_ predicate: @MainActor () -> Bool,
                            file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<100 {
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Timed out waiting for email delivery", file: file, line: line)
    }

    private func enabledConfiguration() -> EmailConfiguration {
        var configuration = EmailConfiguration.defaultQQ
        configuration.isEnabled = true
        return configuration
    }

    private func completionEvent() -> PetMessageEvent {
        var session = SessionInfo(id: "codex:email-test", cwd: "/Projects/Aegis", now: Date(timeIntervalSince1970: 1_765_800_000))
        session.state = .done
        return .completion(session, Date(timeIntervalSince1970: 1_765_800_001))
    }

    private func errorEvent(message: String) -> PetMessageEvent {
        var session = SessionInfo(id: "codex:email-test", cwd: "/Projects/Aegis", now: Date(timeIntervalSince1970: 1_765_800_000))
        session.state = .error
        session.hasPendingError = true
        session.pendingErrorID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        session.pendingErrorMessage = message
        return .error(session, session.pendingErrorID!)
    }
}

private final class MemoryCredentialStore: EmailCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storedPassword: String?

    init(password: String?) { storedPassword = password }

    func password(for configuration: EmailConfiguration) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storedPassword
    }

    func setPassword(_ password: String, for configuration: EmailConfiguration) throws {
        lock.lock()
        storedPassword = password
        lock.unlock()
    }

    func removePassword(for configuration: EmailConfiguration) throws {
        lock.lock()
        storedPassword = nil
        lock.unlock()
    }
}

private final class FakeEmailSender: EmailSending, @unchecked Sendable {
    private let lock = NSLock()
    private var storedMessages: [EmailMessage] = []
    private let failure: Error?

    init(error: Error? = nil) { failure = error }

    var messages: [EmailMessage] {
        lock.lock()
        defer { lock.unlock() }
        return storedMessages
    }

    func send(_ message: EmailMessage, configuration: EmailConfiguration, credential: String) async throws {
        if let failure { throw failure }
        append(message)
    }

    private func append(_ message: EmailMessage) {
        lock.lock()
        storedMessages.append(message)
        lock.unlock()
    }
}

private actor CancellableEmailSender: EmailSending {
    private(set) var attempts = 0
    private(set) var cancellations = 0
    private var startContinuation: CheckedContinuation<Void, Never>?

    func waitForStart() async {
        guard attempts == 0 else { return }
        await withCheckedContinuation { startContinuation = $0 }
    }

    func send(_ message: EmailMessage, configuration: EmailConfiguration, credential: String) async throws {
        attempts += 1
        startContinuation?.resume()
        startContinuation = nil
        do {
            try await Task.sleep(nanoseconds: 30_000_000_000)
        } catch {
            cancellations += 1
            throw error
        }
    }
}
