import Darwin
import Foundation
import PetCore

protocol EmailSending: Sendable {
    func send(_ message: EmailMessage, configuration: EmailConfiguration, credential: String) async throws
}

struct EmailSendError: Error, LocalizedError, Sendable {
    let message: String
    let retryable: Bool

    var errorDescription: String? { message }
}

struct SMTPCommand: Sendable {
    let executableURL: URL
    let arguments: [String]
    let standardInput: Data
    let timeout: TimeInterval
}

struct SMTPProcessResult: Sendable {
    let exitCode: Int32
    let diagnostics: Data
    let didTimeOut: Bool
}

protocol SMTPProcessRunning: Sendable {
    func run(_ command: SMTPCommand) async throws -> SMTPProcessResult
}

struct SMTPMailSender: EmailSending {
    private let processRunner: any SMTPProcessRunning
    private let timeout: TimeInterval

    init() {
        self.init(processRunner: FoundationSMTPProcessRunner(), timeout: 60)
    }

    init(processRunner: any SMTPProcessRunning, timeout: TimeInterval = 60) {
        self.processRunner = processRunner
        self.timeout = timeout
    }

    func send(_ message: EmailMessage, configuration: EmailConfiguration, credential: String) async throws {
        let validatedConfiguration: EmailConfiguration
        do {
            validatedConfiguration = try configuration.validated()
        } catch {
            throw EmailSendError(message: "邮件服务器配置无效", retryable: false)
        }
        guard Self.isSafePassword(credential) else {
            throw EmailSendError(message: "邮件密码包含不支持的控制字符", retryable: false)
        }

        let mimeData: Data
        do {
            mimeData = try message.mimeData(configuration: validatedConfiguration)
        } catch {
            throw EmailSendError(message: "邮件内容无法编码", retryable: false)
        }

        let temporaryDirectory: URL
        let mimeURL: URL
        do {
            (temporaryDirectory, mimeURL) = try Self.writeMessage(mimeData)
        } catch {
            throw EmailSendError(message: "无法准备邮件内容", retryable: true)
        }
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let standardInput = Self.curlConfiguration(configuration: validatedConfiguration,
                                                    credential: credential,
                                                    mimeURL: mimeURL,
                                                    timeout: timeout)
        let command = SMTPCommand(executableURL: URL(fileURLWithPath: "/usr/bin/curl"),
                                  arguments: ["--disable", "--config", "-"],
                                  standardInput: standardInput,
                                  timeout: timeout + 2)

        let result: SMTPProcessResult
        do {
            result = try await processRunner.run(command)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw EmailSendError(message: "连接邮件服务器失败", retryable: true)
        }

        if result.didTimeOut {
            throw EmailSendError(message: "邮件服务器连接超时", retryable: true)
        }
        guard result.exitCode == 0 else {
            throw Self.sendError(exitCode: result.exitCode, diagnostics: result.diagnostics)
        }
    }

    private static func curlConfiguration(configuration: EmailConfiguration, credential: String,
                                          mimeURL: URL, timeout: TimeInterval) -> Data {
        let host = configuration.smtpHost.contains(":") && !configuration.smtpHost.hasPrefix("[")
            ? "[\(configuration.smtpHost)]" : configuration.smtpHost
        let scheme = configuration.security == .tls ? "smtps" : "smtp"
        let url = "\(scheme)://\(host):\(configuration.smtpPort)"
        var lines = [
            "url = \(quoted(url))",
            "user = \(quoted(configuration.username + ":" + credential))",
            "mail-from = \(quoted(configuration.senderAddress))",
            "mail-rcpt = \(quoted(configuration.recipientAddress))",
            "upload-file = \(quoted(mimeURL.path))",
            "output = \"/dev/null\"",
            "connect-timeout = \(quoted(String(min(15, timeout))))",
            "max-time = \(quoted(String(timeout)))",
            "noproxy = \"*\"",
            "silent",
            "show-error"
        ]
        if configuration.security == .startTLS { lines.append("ssl-reqd") }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private static func quoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func isSafePassword(_ credential: String) -> Bool {
        !credential.isEmpty && credential.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
        }
    }

    private static func writeMessage(_ data: Data) throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-email-\(UUID().uuidString)", isDirectory: true)
        guard Darwin.mkdir(directory.path, mode_t(0o700)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let file = directory.appendingPathComponent("message.eml")
        let descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard descriptor >= 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        do {
            try data.withUnsafeBytes { bytes in
                guard let baseAddress = bytes.baseAddress else { return }
                var remaining = bytes.count
                var offset = 0
                while remaining > 0 {
                    let written = Darwin.write(descriptor, baseAddress.advanced(by: offset), remaining)
                    guard written > 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    remaining -= written
                    offset += written
                }
            }
            guard Darwin.close(descriptor) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            Darwin.close(descriptor)
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return (directory, file)
    }

    private static func sendError(exitCode: Int32, diagnostics: Data) -> EmailSendError {
        let serverStatus = smtpStatusCode(in: diagnostics)
        if let serverStatus, (500...599).contains(serverStatus) {
            return EmailSendError(message: "邮件服务器永久拒绝了邮件（\(serverStatus)）", retryable: false)
        }
        if let serverStatus, (400...499).contains(serverStatus) {
            return EmailSendError(message: "邮件服务器暂时无法接受邮件（\(serverStatus)）", retryable: true)
        }

        switch exitCode {
        case 67:
            return EmailSendError(message: "邮件服务器认证失败", retryable: false)
        case 5, 6, 7, 18, 28, 52, 55, 56:
            return EmailSendError(message: "邮件暂时发送失败，请检查网络或稍后重试", retryable: true)
        case 35, 58, 60:
            return EmailSendError(message: "邮件服务器 TLS 安全连接失败", retryable: false)
        default:
            return EmailSendError(message: "邮件发送失败（curl 错误 \(exitCode)）", retryable: true)
        }
    }

    private static func smtpStatusCode(in diagnostics: Data) -> Int? {
        let text = String(decoding: diagnostics, as: UTF8.self)
        guard let expression = try? NSRegularExpression(pattern: #"(?:^|[^0-9])([45][0-9]{2})(?:[^0-9]|$)"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = expression.firstMatch(in: text, range: range),
              let codeRange = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[codeRange])
    }
}

final class FoundationSMTPProcessRunner: SMTPProcessRunning, @unchecked Sendable {
    private let executableURL: URL

    init(executableURL: URL = URL(fileURLWithPath: "/usr/bin/curl")) {
        self.executableURL = executableURL
    }

    func run(_ command: SMTPCommand) async throws -> SMTPProcessResult {
        let processControl = SMTPProcessControl()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        let result = try Self.execute(command, executableURL: self.executableURL,
                                                      processControl: processControl)
                        if processControl.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(returning: result)
                        }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            processControl.cancel()
        }
    }

    private static func execute(_ command: SMTPCommand, executableURL: URL,
                                processControl: SMTPProcessControl) throws -> SMTPProcessResult {
        if processControl.isCancelled { throw CancellationError() }

        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = command.arguments
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            throw EmailSendError(message: "无法启动邮件传输程序", retryable: true)
        }
        processControl.attach(process)

        let diagnostics = SMTPDataCollector(limit: 128 * 1024)
        let outputGroup = DispatchGroup()
        outputGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            _ = outputPipe.fileHandleForReading.readDataToEndOfFile()
            outputGroup.leave()
        }
        outputGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            diagnostics.append(errorPipe.fileHandleForReading.readDataToEndOfFile())
            outputGroup.leave()
        }
        DispatchQueue.global(qos: .utility).async {
            do { try inputPipe.fileHandleForWriting.write(contentsOf: command.standardInput) } catch { }
            try? inputPipe.fileHandleForWriting.close()
        }

        processControl.startTimeout(after: command.timeout)
        process.waitUntilExit()
        outputGroup.wait()
        processControl.clear(process)

        return SMTPProcessResult(exitCode: process.terminationStatus,
                                 diagnostics: diagnostics.data,
                                 didTimeOut: processControl.didTimeOut)
    }
}

private final class SMTPProcessControl: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var timer: DispatchSourceTimer?
    private var cancelled = false
    private var timedOut = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    var didTimeOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }

    func attach(_ process: Process) {
        lock.lock()
        self.process = process
        let shouldTerminate = cancelled
        lock.unlock()
        if shouldTerminate { terminate(process) }
    }

    func clear(_ process: Process) {
        lock.lock()
        if self.process === process { self.process = nil }
        let timer = self.timer
        self.timer = nil
        lock.unlock()
        timer?.cancel()
    }

    func startTimeout(after interval: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + max(0.1, interval))
        timer.setEventHandler { [weak self] in self?.timeOut() }
        lock.lock()
        self.timer = timer
        lock.unlock()
        timer.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let process = self.process
        lock.unlock()
        if let process { terminate(process) }
    }

    private func timeOut() {
        lock.lock()
        timedOut = true
        let process = self.process
        lock.unlock()
        if let process { terminate(process) }
    }

    private func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            guard process.isRunning else { return }
            _ = Darwin.kill(pid, SIGKILL)
        }
    }
}

private final class SMTPDataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var storage = Data()

    init(limit: Int) { self.limit = limit }

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        let available = limit - storage.count
        if available > 0 { storage.append(data.prefix(available)) }
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
