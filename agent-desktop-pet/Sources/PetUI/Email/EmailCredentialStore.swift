import Foundation
import Security
import PetCore

enum EmailCredentialStoreError: Error, Equatable, LocalizedError, Sendable {
    case invalidPassword
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidPassword:
            return "邮件授权码不能为空或包含控制字符"
        case .keychain(let status):
            return "无法访问邮件授权码钥匙串（错误码 \(status)）"
        }
    }
}

protocol EmailCredentialStore: Sendable {
    func password(for configuration: EmailConfiguration) throws -> String?
    func setPassword(_ password: String, for configuration: EmailConfiguration) throws
    func removePassword(for configuration: EmailConfiguration) throws
}

struct KeychainEmailCredentialStore: EmailCredentialStore {
    static let service = "local.claudepet.email"

    func password(for configuration: EmailConfiguration) throws -> String? {
        let account = try account(for: configuration)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw EmailCredentialStoreError.keychain(status) }
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
            throw EmailCredentialStoreError.keychain(errSecDecode)
        }
        return password
    }

    func setPassword(_ password: String, for configuration: EmailConfiguration) throws {
        guard Self.isSafePassword(password) else { throw EmailCredentialStoreError.invalidPassword }
        let account = try account(for: configuration)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: account
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: Data(password.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw EmailCredentialStoreError.keychain(addStatus) }
        } else if status != errSecSuccess {
            throw EmailCredentialStoreError.keychain(status)
        }
    }

    func removePassword(for configuration: EmailConfiguration) throws {
        let account = try account(for: configuration)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw EmailCredentialStoreError.keychain(status)
        }
    }

    private func account(for configuration: EmailConfiguration) throws -> String {
        var candidate = configuration
        candidate.isEnabled = true
        let normalized = try candidate.validated()
        return normalized.senderAddress
    }

    private static func isSafePassword(_ password: String) -> Bool {
        !password.isEmpty && password.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}
