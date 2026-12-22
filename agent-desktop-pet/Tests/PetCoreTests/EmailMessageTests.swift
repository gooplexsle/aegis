import XCTest
@testable import PetCore

final class EmailMessageTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_765_800_000.125)

    func testErrorMessageContainsProjectPathSessionAndFullError() throws {
        var session = SessionInfo(id: "codex:error-1", cwd: "/Users/test/Projects/支付服务", now: date)
        session.pendingErrorMessage = "第一行错误\n第二行：上游服务返回超时，包含完整细节。"
        session.pendingErrorOccurredAt = date
        let message = EmailMessage(event: .error(session, UUID(uuidString: "D5B7CF6E-6E2A-4EBF-8CF8-9E6AB0E0AC52")!))

        XCTAssertTrue(message.subject.contains("[Aegis]"))
        XCTAssertTrue(message.subject.contains("错误"))
        XCTAssertTrue(message.subject.contains("支付服务"))
        XCTAssertTrue(message.body.contains("项目：支付服务"))
        XCTAssertTrue(message.body.contains("工作目录：/Users/test/Projects/支付服务"))
        XCTAssertTrue(message.body.contains("会话：codex:error-1"))
        XCTAssertTrue(message.body.contains("第一行错误\n第二行：上游服务返回超时，包含完整细节。"))
        XCTAssertEqual(message.id, "error-d5b7cf6e-6e2a-4ebf-8cf8-9e6ab0e0ac52")
    }

    func testCompletionMessageUsesStableSessionAndExactDate() throws {
        var session = SessionInfo(id: "codex:完成", cwd: "/项目/网站", now: date)
        session.title = "发布网站 v2"
        let first = EmailMessage(event: .completion(session, date))
        let second = EmailMessage(event: .completion(session, date))

        XCTAssertEqual(first, second)
        XCTAssertTrue(first.subject.contains("完成"))
        XCTAssertTrue(first.subject.contains("发布网站 v2"))
        XCTAssertTrue(first.body.contains("会话标题：发布网站 v2"))
        XCTAssertTrue(first.body.contains("项目：网站"))
        XCTAssertTrue(first.body.contains("状态：已完成"))
        XCTAssertTrue(first.body.contains("工作目录：/项目/网站"))
        XCTAssertTrue(first.id.hasPrefix("completion-"))
    }

    func testCompletionMessageFallsBackToProjectAndBoundsSubjectTitle() {
        let session = SessionInfo(id: "codex:完成-fallback", cwd: "/项目/网站", now: date)
        let fallback = EmailMessage(event: .completion(session, date))
        XCTAssertEqual(fallback.subject, "[Aegis] 完成 · 网站")
        XCTAssertFalse(fallback.body.contains("会话标题："))

        var blankTitleSession = session
        blankTitleSession.title = " \n \t "
        let blankTitleMessage = EmailMessage(event: .completion(blankTitleSession, date))
        XCTAssertEqual(blankTitleMessage.subject, "[Aegis] 完成 · 网站")
        XCTAssertFalse(blankTitleMessage.body.contains("会话标题："))

        var titledSession = session
        titledSession.title = "  " + String(repeating: "x", count: 180) + "\nextra  "
        let titledMessage = EmailMessage(event: .completion(titledSession, date))
        XCTAssertLessThanOrEqual(titledMessage.subject.count, "[Aegis] 完成 · ".count + 120)
        XCTAssertFalse(titledMessage.subject.contains("\n"))
        XCTAssertTrue(titledMessage.body.contains("会话标题：" + String(repeating: "x", count: 180) + " extra"))
    }

    func testMimeEncodesUnicodeSubjectBodyAndSafeHeaders() throws {
        let session = SessionInfo(id: "codex:邮件", cwd: "/项目/支付", now: date)
        let message = EmailMessage(event: .completion(session, date))
        let configuration = EmailConfiguration(isEnabled: true, smtpHost: "smtp.example.com",
                                               username: "sender@example.com", senderAddress: "sender@example.com",
                                               recipientAddress: "receiver@example.com")
        let mime = String(data: try message.mimeData(configuration: configuration), encoding: .utf8)!

        XCTAssertTrue(mime.contains("From: <sender@example.com>\r\n"))
        XCTAssertTrue(mime.contains("To: <receiver@example.com>\r\n"))
        XCTAssertTrue(mime.contains("Subject: =?UTF-8?B?"))
        XCTAssertTrue(mime.contains("Content-Transfer-Encoding: base64\r\n\r\n"))
        XCTAssertFalse(mime.contains("\n\n项目"))
        XCTAssertTrue(mime.contains("Message-ID: <"))
    }

    func testConfigurationRejectsHeaderInjectionAndNormalizesWhitespace() throws {
        let defaults = EmailConfiguration()
        XCTAssertFalse(defaults.isEnabled)
        XCTAssertEqual(defaults.smtpHost, "smtp.qq.com")
        XCTAssertEqual(defaults.smtpPort, 465)
        XCTAssertEqual(defaults.security, .tls)
        XCTAssertEqual(defaults.senderAddress, "1509693283@qq.com")
        XCTAssertEqual(defaults.recipientAddress, "1509693283@qq.com")

        let configuration = EmailConfiguration(isEnabled: true, smtpHost: " smtp.example.com ", smtpPort: 587,
                                               security: .startTLS, username: " user ",
                                               senderAddress: "from@example.com", recipientAddress: "to@example.com ")
        let normalized = try configuration.validated()
        XCTAssertEqual(normalized.smtpHost, "smtp.example.com")
        XCTAssertEqual(normalized.username, "user")
        XCTAssertEqual(normalized.recipientAddress, "to@example.com")

        XCTAssertThrowsError(try EmailConfiguration(isEnabled: true,
                                                    smtpHost: "smtp.example.com\r\nX-Evil: yes",
                                                    username: "user", senderAddress: "from@example.com",
                                                    recipientAddress: "to@example.com").validated())
        XCTAssertThrowsError(try EmailConfiguration(isEnabled: true,
                                                    smtpHost: "smtp.example.com",
                                                    username: "user", senderAddress: "from@example.com\r\nBcc: evil@example.com",
                                                    recipientAddress: "to@example.com").validated())
    }

    func testLegacyConfigurationIgnoresFormerDeliveryMethod() throws {
        let data = Data("{\"isEnabled\":true,\"deliveryMethod\":\"mailApp\",\"smtpHost\":\"smtp.example.com\",\"smtpPort\":465,\"security\":\"tls\",\"username\":\"u@example.com\",\"senderAddress\":\"u@example.com\",\"recipientAddress\":\"to@example.com\"}".utf8)
        let configuration = try JSONDecoder().decode(EmailConfiguration.self, from: data)
        XCTAssertEqual(configuration.smtpHost, "smtp.example.com")
        XCTAssertNoThrow(try configuration.validated())
    }

    func testLongErrorIsBase64WrappedAndMIMEUsesCRLF() throws {
        var session = SessionInfo(id: "codex:long", cwd: "/work", now: date)
        session.pendingErrorMessage = String(repeating: "错误详情。", count: 500)
        let message = EmailMessage(event: .error(session, UUID()))
        let configuration = EmailConfiguration(smtpHost: "smtp.example.com", username: "u",
                                               senderAddress: "from@example.com", recipientAddress: "to@example.com")
        let data = try message.mimeData(configuration: configuration)
        let mime = String(data: data, encoding: .utf8)!
        XCTAssertTrue(mime.contains("\r\n\r\n"))
        XCTAssertFalse(mime.contains("\n" + "\n" + "错误详情"))
        for line in mime.split(separator: "\r\n", omittingEmptySubsequences: false) {
            XCTAssertLessThanOrEqual(line.utf8.count, 998)
        }
    }
}
