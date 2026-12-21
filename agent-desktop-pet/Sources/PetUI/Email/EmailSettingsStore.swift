import Foundation
import PetCore

struct EmailSettingsStore {
    private struct LegacySettingsEnvelope: Decodable {
        let configuration: EmailConfiguration
    }

    let url: URL

    init(url: URL = PetPaths.standard.root.appendingPathComponent("email-settings.json")) {
        self.url = url
    }

    func load() throws -> EmailConfiguration {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return EmailConfiguration()
        }

        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        let configuration: EmailConfiguration

        let jsonObject = try JSONSerialization.jsonObject(with: data)
        if let jsonDictionary = jsonObject as? [String: Any],
           jsonDictionary["configuration"] != nil {
            configuration = try decoder.decode(LegacySettingsEnvelope.self, from: data).configuration
        } else {
            // Earlier versions stored the SMTP configuration directly at the
            // top level. EmailConfiguration ignores the removed deliveryMethod
            // key when decoding that format.
            configuration = try decoder.decode(EmailConfiguration.self, from: data)
        }

        return try normalized(configuration)
    }

    func save(_ configuration: EmailConfiguration) throws {
        let normalized = try normalized(configuration)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(normalized)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try SecureFile.write(data, to: url, mode: 0o600)
    }

    private func normalized(_ configuration: EmailConfiguration) throws -> EmailConfiguration {
        var candidate = configuration
        candidate.isEnabled = true
        var result = try candidate.validated()
        result.isEnabled = configuration.isEnabled
        return result
    }
}
