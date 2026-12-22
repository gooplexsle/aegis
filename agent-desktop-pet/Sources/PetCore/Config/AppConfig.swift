import Foundation
import Darwin

/// Runtime file locations. The legacy ClaudePet support directory is retained for upgrade compatibility.
public struct PetPaths: Sendable {
    public let root: URL
    public let codexHome: URL

    public init(root: URL? = nil, codexHome: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let codexHomeFromEnvironment = ProcessInfo.processInfo.environment["CODEX_HOME"]
            .map { NSString(string: $0).expandingTildeInPath }
        self.root = root ?? home.appendingPathComponent("Library/Application Support/ClaudePet", isDirectory: true)
        self.codexHome = codexHome ?? codexHomeFromEnvironment.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".codex", isDirectory: true)
    }

    public static let standard = PetPaths()

    public var config: URL { root.appendingPathComponent("config.json") }
    public var errorHistory: URL { root.appendingPathComponent("errors.json") }
    public var completionHistory: URL { root.appendingPathComponent("completions.json") }
    public var bin: URL { root.appendingPathComponent("bin", isDirectory: true) }
    public var hookScript: URL { bin.appendingPathComponent("pet-hook.zsh") }
    /// curl 配置（URL + token 头），0600。token 不出现在命令行参数里，`ps` 看不到。
    public var curlConfig: URL { bin.appendingPathComponent("curl.cfg") }
    public var backups: URL { root.appendingPathComponent("backups", isDirectory: true) }
    public var codexHooks: URL { codexHome.appendingPathComponent("hooks.json") }
    public var codexSessionIndex: URL { codexHome.appendingPathComponent("session_index.jsonl") }

    /// 建目录（0700）。
    public func ensureDirectories() throws {
        for dir in [root, bin, backups] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }
}

/// `config.json`（0600）：接收端端口 + 共享 token。
public struct AppConfig: Codable, Sendable, Equatable {
    public static let defaultPort: UInt16 = 47615

    public var port: UInt16
    public var token: String

    public init(port: UInt16 = AppConfig.defaultPort, token: String = AppConfig.makeToken()) {
        self.port = port
        self.token = token
    }

    private enum CodingKeys: String, CodingKey { case port, token }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        port = try values.decodeIfPresent(UInt16.self, forKey: .port) ?? Self.defaultPort
        token = try values.decode(String.self, forKey: .token)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(port, forKey: .port)
        try values.encode(token, forKey: .token)
    }

    /// 32 字节随机数（SystemRandomNumberGenerator 在 Apple 平台是密码学安全的），hex 编码。
    public static func makeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<4).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
    }

    /// 读取；不存在或损坏时生成新的并写回。
    public static func loadOrCreate(paths: PetPaths = .standard) throws -> AppConfig {
        if let data = try? Data(contentsOf: paths.config),
           let config = try? JSONDecoder().decode(AppConfig.self, from: data), config.token.count >= 32 {
            return config
        }
        let config = AppConfig()
        try config.save(paths: paths)
        return config
    }

    public func save(paths: PetPaths = .standard) throws {
        try paths.ensureDirectories()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try SecureFile.write(try encoder.encode(self), to: paths.config, mode: 0o600)
    }
}

/// 原子写入并设置权限（先写同目录临时文件再 rename）。
public enum SecureFile {
    public static func write(_ data: Data, to url: URL, mode: Int) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data,
                                             attributes: [.posixPermissions: mode]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp.path])
        }
        do {
            // POSIX rename replaces an existing file atomically on the same volume.
            // FileManager.replaceItemAt can fail on macOS even when both paths are valid.
            guard Darwin.rename(temp.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }
}
