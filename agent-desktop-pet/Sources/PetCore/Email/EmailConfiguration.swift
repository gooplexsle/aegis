import Foundation

public enum EmailConfigurationError: Error, Equatable, Sendable, LocalizedError {
    case invalidField(String)

    public var errorDescription: String? {
        switch self {
        case .invalidField(let field):
            return "邮件配置无效：\(field)"
        }
    }
}

/// SMTP connection details. The SMTP password is stored separately and supplied by
/// the platform keychain at send time.
public struct EmailConfiguration: Codable, Equatable, Sendable {
    public enum ConnectionSecurity: String, Codable, CaseIterable, Sendable {
        case tls
        case startTLS
    }

    public var isEnabled: Bool
    public var smtpHost: String
    public var smtpPort: Int
    public var security: ConnectionSecurity
    public var username: String
    public var senderAddress: String
    public var recipientAddress: String

    public init(isEnabled: Bool = false,
                smtpHost: String = "smtp.qq.com",
                smtpPort: Int = 465,
                security: ConnectionSecurity = .tls,
                username: String = "1509693283@qq.com",
                senderAddress: String = "1509693283@qq.com",
                recipientAddress: String = "1509693283@qq.com") {
        self.isEnabled = isEnabled
        self.smtpHost = smtpHost
        self.smtpPort = smtpPort
        self.security = security
        self.username = username
        self.senderAddress = senderAddress
        self.recipientAddress = recipientAddress
    }

    /// Returns a trimmed, sendable configuration and rejects values that could
    /// corrupt SMTP commands or message headers.
    public func validated() throws -> EmailConfiguration {
        var normalized = self
        normalized.smtpHost = smtpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.senderAddress = senderAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.recipientAddress = recipientAddress.trimmingCharacters(in: .whitespacesAndNewlines)

        if !isEnabled {
            return normalized
        }

        guard Self.isValidEmailAddress(normalized.recipientAddress) else {
            throw EmailConfigurationError.invalidField("收件邮箱")
        }
        guard Self.isValidSMTPHost(normalized.smtpHost) else {
            throw EmailConfigurationError.invalidField("SMTP 服务器地址")
        }
        guard (1...65_535).contains(normalized.smtpPort) else {
            throw EmailConfigurationError.invalidField("SMTP 端口")
        }
        guard Self.isSafeText(normalized.username), !normalized.username.isEmpty else {
            throw EmailConfigurationError.invalidField("SMTP 用户名")
        }
        guard Self.isValidEmailAddress(normalized.senderAddress) else {
            throw EmailConfigurationError.invalidField("发件邮箱")
        }
        return normalized
    }

    /// Validates fields required to construct an SMTP message even when the
    /// caller is testing MIME output with the feature toggle turned off.
    public func validatedForSending() throws -> EmailConfiguration {
        var copy = self
        copy.isEnabled = true
        return try copy.validated()
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, smtpHost, smtpPort, security, username, senderAddress, recipientAddress
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try values.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        // Ignore the former deliveryMethod key in saved settings. Email delivery
        // now always uses the configured SMTP server.
        smtpHost = try values.decodeIfPresent(String.self, forKey: .smtpHost) ?? "smtp.qq.com"
        smtpPort = try values.decodeIfPresent(Int.self, forKey: .smtpPort) ?? 465
        security = try values.decodeIfPresent(ConnectionSecurity.self, forKey: .security) ?? .tls
        username = try values.decodeIfPresent(String.self, forKey: .username) ?? "1509693283@qq.com"
        senderAddress = try values.decodeIfPresent(String.self, forKey: .senderAddress) ?? "1509693283@qq.com"
        recipientAddress = try values.decodeIfPresent(String.self, forKey: .recipientAddress) ?? "1509693283@qq.com"
    }

    static func isSafeText(_ value: String) -> Bool {
        guard !value.unicodeScalars.contains(where: { scalar in
            scalar == "\r" || scalar == "\n" || scalar.properties.isWhitespace && scalar != " "
                || scalar.value < 0x20 || scalar.value == 0x7F
        }) else { return false }
        return !value.contains("\n") && !value.contains("\r")
    }

    static func isValidSMTPHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253, isSafeText(host), !host.contains(" ") else {
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !labels.isEmpty, labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 }) else {
            return false
        }
        return labels.allSatisfy { label in
            guard !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            return label.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 0x30 && scalar.value <= 0x39)
                    || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                    || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                    || scalar == "-"
            }
        }
    }

    static func isValidEmailAddress(_ address: String) -> Bool {
        guard !address.isEmpty, address.utf8.count <= 254, isSafeText(address),
              !address.contains(where: { $0 == " " || $0 == "\t" }) else { return false }
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = String(parts[0])
        let domain = String(parts[1])
        guard !local.isEmpty, local.utf8.count <= 64, !local.hasPrefix("."), !local.hasSuffix("."),
              !local.contains("..") else { return false }
        let allowedLocal = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.!#$%&'*+/=?^_`{|}~-"
        guard local.allSatisfy({ allowedLocal.contains($0) }) else { return false }
        return isValidSMTPHost(domain)
    }
}
