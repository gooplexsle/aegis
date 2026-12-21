import Foundation
import PetCore
import XCTest
@testable import PetUI

final class SMTPMailSenderTests: XCTestCase {
    func testImplicitTLSKeepsCredentialsOutOfArgumentsAndCleansPrivateMessageFile() async throws {
        let runner = RecordingSMTPProcessRunner()
        let sender = SMTPMailSender(processRunner: runner)
        let message = EmailMessage(event: errorEvent(message: "服务调用失败"))
        let configuration = makeConfiguration(security: .tls, port: 465)

        try await sender.send(message, configuration: configuration, credential: "mypass:word\\safe\"quoted")

        let command = try XCTUnwrap(runner.lastCommand)
        XCTAssertEqual(command.arguments, ["--disable", "--config", "-"])
        let arguments = command.arguments.joined(separator: " ")
        XCTAssertFalse(arguments.contains(configuration.username))
        XCTAssertFalse(arguments.contains("mypass"))

        let curlConfiguration = String(decoding: command.standardInput, as: UTF8.self)
        XCTAssertTrue(curlConfiguration.contains("url = \"smtps://smtp.example.com:465\""))
        XCTAssertTrue(curlConfiguration.contains("user = \"\(configuration.username):mypass:word"))
        XCTAssertFalse(curlConfiguration.contains("ssl-reqd"))
        XCTAssertTrue(runner.messageFileWasPrivate)
        XCTAssertEqual(runner.messageDataWhileSending, try message.mimeData(configuration: configuration))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(runner.messageURL?.path)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(runner.messageDirectoryURL?.path)))
    }

    func testStartTLSRequiresVerifiedSMTPUpgrade() async throws {
        let runner = RecordingSMTPProcessRunner()
        let sender = SMTPMailSender(processRunner: runner)

        try await sender.send(EmailMessage(event: completionEvent()),
                              configuration: makeConfiguration(security: .startTLS, port: 587),
                              credential: "test-credential")

        let input = String(decoding: try XCTUnwrap(runner.lastCommand).standardInput, as: UTF8.self)
        XCTAssertTrue(input.contains("url = \"smtp://smtp.example.com:587\""))
        XCTAssertTrue(input.contains("ssl-reqd"))
    }

    func testPasswordWithControlCharactersIsRejectedBeforeRunningCurl() async {
        let runner = RecordingSMTPProcessRunner()
        let sender = SMTPMailSender(processRunner: runner)

        do {
            try await sender.send(EmailMessage(event: errorEvent(message: "failure")),
                                  configuration: makeConfiguration(security: .tls, port: 465),
                                  credential: "safe\r\nmail-from = \"attacker@example.com\"")
            XCTFail("Expected a credential validation error")
        } catch let error as EmailSendError {
            XCTAssertFalse(error.retryable)
            XCTAssertFalse(error.message.contains("attacker"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertNil(runner.lastCommand)
    }

    func testServerStatusIsClassifiedWithoutSurfacingRawDiagnostics() async {
        let runner = RecordingSMTPProcessRunner(result: SMTPProcessResult(
            exitCode: 55,
            diagnostics: Data("curl: (55) RCPT failed: 550 mailbox user@example.com rejected".utf8),
            didTimeOut: false
        ))
        let sender = SMTPMailSender(processRunner: runner)

        do {
            try await sender.send(EmailMessage(event: errorEvent(message: "failure")),
                                  configuration: makeConfiguration(security: .tls, port: 465),
                                  credential: "do-not-return-this")
            XCTFail("Expected SMTP rejection")
        } catch let error as EmailSendError {
            XCTAssertFalse(error.retryable)
            XCTAssertTrue(error.message.contains("550"))
            XCTAssertFalse(error.message.contains("user@example.com"))
            XCTAssertFalse(error.message.contains("do-not-return-this"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testTemporaryServerStatusAndTimeoutAreRetryable() async throws {
        let temporaryRunner = RecordingSMTPProcessRunner(result: SMTPProcessResult(
            exitCode: 55,
            diagnostics: Data("curl: (55) RCPT failed: 450 try again".utf8),
            didTimeOut: false
        ))
        let sender = SMTPMailSender(processRunner: temporaryRunner)
        do {
            try await sender.send(EmailMessage(event: completionEvent()),
                                  configuration: makeConfiguration(security: .tls, port: 465),
                                  credential: "test-credential")
            XCTFail("Expected temporary SMTP error")
        } catch let error as EmailSendError {
            XCTAssertTrue(error.retryable)
            XCTAssertEqual(error.message, "邮件服务器暂时无法接受邮件（450）")
        }

        let timeoutRunner = RecordingSMTPProcessRunner(result: SMTPProcessResult(
            exitCode: 15,
            diagnostics: Data(),
            didTimeOut: true
        ))
        do {
            try await SMTPMailSender(processRunner: timeoutRunner)
                .send(EmailMessage(event: completionEvent()),
                      configuration: makeConfiguration(security: .tls, port: 465),
                      credential: "test-credential")
            XCTFail("Expected a timeout")
        } catch let error as EmailSendError {
            XCTAssertTrue(error.retryable)
            XCTAssertEqual(error.message, "邮件服务器连接超时")
        }
    }

    func testAuthenticationFailureIsPermanentAndDoesNotRevealPassword() async {
        let runner = RecordingSMTPProcessRunner(result: SMTPProcessResult(
            exitCode: 67,
            diagnostics: Data("curl: (67) login denied for user@example.com".utf8),
            didTimeOut: false
        ))
        do {
            try await SMTPMailSender(processRunner: runner)
                .send(EmailMessage(event: completionEvent()),
                      configuration: makeConfiguration(security: .tls, port: 465),
                      credential: "test-credential")
            XCTFail("Expected an authentication error")
        } catch let error as EmailSendError {
            XCTAssertFalse(error.retryable)
            XCTAssertEqual(error.message, "邮件服务器认证失败")
            XCTAssertFalse(error.message.contains("secret-test-credential"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testCancellationTerminatesTheTransportProcess() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-smtp-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("fake-curl")
        try Data("#!/bin/sh\nexec /bin/sleep 30\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let sender = SMTPMailSender(processRunner: FoundationSMTPProcessRunner(executableURL: executable),
                                    timeout: 30)
        let task = Task {
            try await sender.send(EmailMessage(event: completionEvent()),
                                  configuration: makeConfiguration(security: .tls, port: 465),
                                  credential: "test-credential")
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func makeConfiguration(security: EmailConfiguration.ConnectionSecurity,
                                   port: Int) -> EmailConfiguration {
        EmailConfiguration(isEnabled: true,
                           smtpHost: "smtp.example.com",
                           smtpPort: port,
                           security: security,
                           username: "sender@example.com",
                           senderAddress: "sender@example.com",
                           recipientAddress: "recipient@example.net")
    }

    private func errorEvent(message: String) -> PetMessageEvent {
        var session = SessionInfo(id: "codex:smtp-error", cwd: "/Projects/Aegis", now: Date(timeIntervalSince1970: 1_765_800_000))
        session.state = .error
        session.hasPendingError = true
        session.pendingErrorID = UUID()
        session.pendingErrorMessage = message
        return .error(session, session.pendingErrorID!)
    }

    private func completionEvent() -> PetMessageEvent {
        var session = SessionInfo(id: "codex:smtp-completion", cwd: "/Projects/Aegis", now: Date(timeIntervalSince1970: 1_765_800_000))
        session.state = .done
        session.lastCompletedTurnAt = Date(timeIntervalSince1970: 1_765_800_001)
        return .completion(session, session.lastCompletedTurnAt!)
    }
}

private final class RecordingSMTPProcessRunner: SMTPProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let result: SMTPProcessResult
    private var command: SMTPCommand?
    private var storedMessageURL: URL?
    private var storedDirectoryURL: URL?
    private var storedMessageData: Data?
    private var storedMessageFileWasPrivate = false

    init(result: SMTPProcessResult = SMTPProcessResult(exitCode: 0, diagnostics: Data(), didTimeOut: false)) {
        self.result = result
    }

    func run(_ command: SMTPCommand) async throws -> SMTPProcessResult {
        let input = String(decoding: command.standardInput, as: UTF8.self)
        let line = input.split(separator: "\n").first { $0.hasPrefix("upload-file = ") }
        let path = line.map { rawLine in
            rawLine.dropFirst("upload-file = \"".count).dropLast().replacingOccurrences(of: "\\\\", with: "\\")
        }
        let messageURL = path.map { URL(fileURLWithPath: String($0)) }
        lock.lock()
        self.command = command
        storedMessageURL = messageURL
        storedDirectoryURL = messageURL?.deletingLastPathComponent()
        storedMessageData = messageURL.flatMap { try? Data(contentsOf: $0) }
        if let messageURL,
           let attributes = try? FileManager.default.attributesOfItem(atPath: messageURL.path),
           let permissions = attributes[.posixPermissions] as? NSNumber {
            storedMessageFileWasPrivate = permissions.intValue & 0o777 == 0o600
        }
        lock.unlock()
        return result
    }

    var lastCommand: SMTPCommand? {
        lock.lock()
        defer { lock.unlock() }
        return command
    }

    var messageURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return storedMessageURL
    }

    var messageDirectoryURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return storedDirectoryURL
    }

    var messageDataWhileSending: Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedMessageData
    }

    var messageFileWasPrivate: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storedMessageFileWasPrivate
    }
}
