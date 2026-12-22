import Foundation

public enum EmailMessageError: Error, Equatable, Sendable, LocalizedError {
    case invalidConfiguration(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message): return "邮件无法生成：\(message)"
        }
    }
}

public struct EmailMessage: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let subject: String
    public let body: String
    public let createdAt: Date

    public init(id: String, subject: String, body: String, createdAt: Date) {
        self.id = id
        self.subject = subject
        self.body = body
        self.createdAt = createdAt
    }

    public init(event: PetMessageEvent) {
        switch event {
        case .error(let session, let errorID):
            id = Self.errorID(errorID)
            subject = "[Aegis] 错误 · \(Self.subjectProject(session.project))"
            body = Self.errorBody(session: session)
            createdAt = session.pendingErrorOccurredAt ?? session.lastEventAt
        case .completion(let session, let completedAt):
            id = Self.completionID(sessionID: session.id, at: completedAt)
            subject = "[Aegis] 完成 · \(Self.completionSubjectTitle(session: session))"
            body = Self.completionBody(session: session, completedAt: completedAt)
            createdAt = completedAt
        }
    }

    public static func test(at date: Date = Date()) -> EmailMessage {
        let session = SessionInfo(id: "aegis:test:email", cwd: "/Aegis-Test/邮件测试", now: date)
        return EmailMessage(event: .completion(session, date))
    }

    public func mimeData(configuration: EmailConfiguration) throws -> Data {
        let normalized: EmailConfiguration
        do {
            normalized = try configuration.validatedForSending()
        } catch let error as EmailConfigurationError {
            throw EmailMessageError.invalidConfiguration(error.localizedDescription)
        }

        let crlf = "\r\n"
        let date = Self.rfc2822Date(createdAt)
        let encodedSubject = Self.rfc2047(subject)
        let encodedBody = Self.wrapBase64(Data(body.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").data(using: .utf8) ?? Data()))
        let messageID = "<\(Self.messageIDToken(id))@aegis.local>"
        let headers = [
            "Date: \(date)",
            "From: <\(normalized.senderAddress)>",
            "To: <\(normalized.recipientAddress)>",
            "Subject: \(encodedSubject)",
            "Message-ID: \(messageID)",
            "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=UTF-8",
            "Content-Transfer-Encoding: base64"
        ].joined(separator: crlf)
        return Data((headers + crlf + crlf + encodedBody + crlf).utf8)
    }

    public static func errorID(_ errorID: UUID) -> String {
        "error-\(errorID.uuidString.lowercased())"
    }

    public static func completionID(sessionID: String, at date: Date) -> String {
        "completion-\(urlSafeBase64(Data(sessionID.utf8)))-\(date.timeIntervalSince1970.bitPattern)"
    }

    private static func errorBody(session: SessionInfo) -> String {
        let message = session.pendingErrorMessage?.isEmpty == false
            ? session.pendingErrorMessage!
            : "Codex 未提供错误详情。"
        return [
            "Aegis 错误通知",
            "项目：\(session.project)",
            "工作目录：\(session.cwd ?? "未记录")",
            "会话：\(session.id)",
            "发生时间：\(iso8601(session.pendingErrorOccurredAt ?? session.lastEventAt))",
            "错误详情：",
            message
        ].joined(separator: "\n")
    }

    private static func completionBody(session: SessionInfo, completedAt: Date) -> String {
        var lines = [
            "Aegis 任务完成通知",
            "项目：\(session.project)",
            "工作目录：\(session.cwd ?? "未记录")",
            "会话：\(session.id)",
            "完成时间：\(iso8601(completedAt))",
            "状态：已完成"
        ]
        if let title = session.title.map(oneLineTitle), !title.isEmpty {
            lines.insert("会话标题：\(title)", at: 1)
        }
        return lines.joined(separator: "\n")
    }

    private static func completionSubjectTitle(session: SessionInfo) -> String {
        let value = session.title.map(oneLineTitle).flatMap { $0.isEmpty ? nil : $0 } ?? session.project
        return String(subjectProject(value).prefix(120))
    }

    private static func oneLineTitle(_ title: String) -> String {
        title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func subjectProject(_ project: String) -> String {
        let oneLine = project.unicodeScalars.map { scalar -> String in
            if scalar == "\r" || scalar == "\n" || scalar.value < 0x20 || scalar.value == 0x7F { return " " }
            return String(scalar)
        }.joined().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return oneLine.isEmpty ? "未记录项目" : String(oneLine.prefix(160))
    }

    private static func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private static func rfc2822Date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: date)
    }

    private static func rfc2047(_ value: String) -> String {
        "=?UTF-8?B?\(Data(value.utf8).base64EncodedString())?="
    }

    private static func wrapBase64(_ data: Data, width: Int = 76) -> String {
        let value = data.base64EncodedString()
        guard !value.isEmpty else { return "" }
        var lines: [String] = []
        var start = value.startIndex
        while start < value.endIndex {
            let end = value.index(start, offsetBy: width, limitedBy: value.endIndex) ?? value.endIndex
            lines.append(String(value[start..<end]))
            start = end
        }
        return lines.joined(separator: "\r\n")
    }

    private static func messageIDToken(_ id: String) -> String {
        urlSafeBase64(Data(id.utf8))
    }

    private static func urlSafeBase64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
