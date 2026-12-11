import Foundation

/// Installs the supported Codex lifecycle hooks into `~/.codex/hooks.json`.
public struct CodexHookInstaller {
    public static let events = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
        "PostToolUse", "PostModelRequest", "Stop", "Interrupt", "SessionEnd"
    ]
    public static let marker = "--agent codex"

    public enum InstallerError: Error, CustomStringConvertible {
        case notAnObject
        case invalidJSON

        public var description: String {
            switch self {
            case .notAnObject: return "Codex hooks.json 顶层不是 JSON 对象，未做任何修改"
            case .invalidJSON: return "Codex hooks.json 不是合法 JSON，未做任何修改"
            }
        }
    }

    public enum Status: Equatable {
        case notInstalled
        case installed
        case partial(missing: [String])
    }

    public let paths: PetPaths

    public init(paths: PetPaths = .standard) { self.paths = paths }

    var preInstallBackup: URL { paths.backups.appendingPathComponent("codex-hooks.json.pre-install") }
    var preInstallAbsent: URL { paths.backups.appendingPathComponent("codex-hooks.json.pre-install.absent") }

    public var hookCommand: String { "\(Self.shellQuote(paths.hookScript.path)) --agent codex" }

    public func status() throws -> Status {
        guard let loaded = try load() else { return .notInstalled }
        let hooks = loaded.object["hooks"] as? [String: Any] ?? [:]
        let present = Self.events.filter { event in
            (hooks[event] as? [Any] ?? []).contains { Self.isOurs(group: $0) }
        }
        if present.isEmpty { return .notInstalled }
        let missing = Self.events.filter { !present.contains($0) }
        return missing.isEmpty ? .installed : .partial(missing: missing)
    }

    @discardableResult
    public func install(config: AppConfig) throws -> URL? {
        try CodexHookScript.write(config: config, paths: paths)
        let loaded = try load()
        var root = loaded?.object ?? [:]
        var backup: URL?

        if let loaded {
            backup = paths.backups.appendingPathComponent("codex-hooks.json.\(Self.stamp())")
            try SecureFile.write(loaded.bytes, to: backup!, mode: 0o600)
            let previousEntries = Self.removeOurs(from: &root)
            if previousEntries == 0, !FileManager.default.fileExists(atPath: preInstallBackup.path) {
                try SecureFile.write(loaded.bytes, to: preInstallBackup, mode: 0o600)
                try? FileManager.default.removeItem(at: preInstallAbsent)
            }
        } else {
            try SecureFile.write(Data(), to: preInstallAbsent, mode: 0o600)
            try? FileManager.default.removeItem(at: preInstallBackup)
        }

        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for event in Self.events {
            var groups = hooks[event] as? [Any] ?? []
            groups.append(ourGroup(for: event))
            hooks[event] = groups
        }
        root["hooks"] = hooks
        try save(root, mode: loaded?.mode ?? 0o600)
        return backup
    }

    public func uninstall() throws -> Int {
        guard let loaded = try load() else { return 0 }
        var root = loaded.object
        let removed = Self.removeOurs(from: &root)
        guard removed > 0 else { return 0 }

        try SecureFile.write(loaded.bytes,
                             to: paths.backups.appendingPathComponent("codex-hooks.json.\(Self.stamp()).pre-uninstall"),
                             mode: 0o600)
        if let original = try? Data(contentsOf: preInstallBackup),
           let object = try? JSONSerialization.jsonObject(with: original) as? [String: Any],
           NSDictionary(dictionary: object).isEqual(to: root) {
            try SecureFile.write(original, to: paths.codexHooks, mode: loaded.mode)
            return removed
        }
        if root.isEmpty, FileManager.default.fileExists(atPath: preInstallAbsent.path) {
            try FileManager.default.removeItem(at: paths.codexHooks)
            return removed
        }
        try save(root, mode: loaded.mode)
        return removed
    }

    private func ourGroup(for event: String) -> [String: Any] {
        var command: [String: Any] = [
            "type": "command",
            "command": hookCommand,
            "timeout": 1
        ]
        if event != "SessionEnd" { command["async"] = true }
        return ["hooks": [command]]
    }

    private static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    @discardableResult
    static func removeOurs(from root: inout [String: Any]) -> Int {
        guard var hooks = root["hooks"] as? [String: Any] else { return 0 }
        var removed = 0
        for (event, value) in hooks {
            guard let groups = value as? [Any] else { continue }
            var kept: [Any] = []
            for group in groups {
                guard var dictionary = group as? [String: Any],
                      let list = dictionary["hooks"] as? [Any] else {
                    kept.append(group)
                    continue
                }
                let rest = list.filter { !isOurs(hook: $0) }
                removed += list.count - rest.count
                if rest.count == list.count { kept.append(group); continue }
                if rest.isEmpty { continue }
                dictionary["hooks"] = rest
                kept.append(dictionary)
            }
            if kept.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = kept }
        }
        guard removed > 0 else { return 0 }
        if hooks.isEmpty { root.removeValue(forKey: "hooks") } else { root["hooks"] = hooks }
        return removed
    }

    static func isOurs(hook: Any) -> Bool {
        ((hook as? [String: Any])?["command"] as? String)?.contains(marker) ?? false
    }

    static func isOurs(group: Any) -> Bool {
        ((group as? [String: Any])?["hooks"] as? [Any])?.contains { isOurs(hook: $0) } ?? false
    }

    private struct Loaded {
        var bytes: Data
        var object: [String: Any]
        var mode: Int
    }

    private func load() throws -> Loaded? {
        guard FileManager.default.fileExists(atPath: paths.codexHooks.path) else { return nil }
        let bytes = try Data(contentsOf: paths.codexHooks)
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.codexHooks.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed])
        } catch {
            throw InstallerError.invalidJSON
        }
        guard let object = parsed as? [String: Any] else { throw InstallerError.notAnObject }
        return Loaded(bytes: bytes, object: object, mode: mode)
    }

    private func save(_ root: [String: Any], mode: Int) throws {
        var data = try JSONSerialization.data(withJSONObject: root,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        try FileManager.default.createDirectory(at: paths.codexHome, withIntermediateDirectories: true)
        try SecureFile.write(data, to: paths.codexHooks, mode: mode)
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

