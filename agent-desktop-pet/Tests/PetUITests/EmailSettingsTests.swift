import XCTest
import PetCore
@testable import PetUI

@MainActor
final class EmailSettingsTests: XCTestCase {
    func testDraftFollowsSenderAsSMTPUsernameAndValidatesBothAddresses() throws {
        let draft = EmailSettingsDraft(senderAddress: " from@qq.com ", recipientAddress: " 1509693283@qq.com ")
        var original = EmailConfiguration()
        original.isEnabled = false

        let configuration = try draft.configuration(basedOn: original, enabled: true)

        XCTAssertEqual(configuration.senderAddress, "from@qq.com")
        XCTAssertEqual(configuration.username, "from@qq.com")
        XCTAssertEqual(configuration.recipientAddress, "1509693283@qq.com")
        XCTAssertTrue(configuration.isEnabled)
    }

    func testDraftRejectsHeaderInjection() {
        let draft = EmailSettingsDraft(senderAddress: "from@qq.com\r\nBcc:bad@example.com",
                                       recipientAddress: "to@qq.com")
        XCTAssertThrowsError(try draft.configuration(basedOn: EmailConfiguration(), enabled: true))
    }

    func testStoreReturnsQQDefaultsAndRoundTripsWithoutPassword() throws {
        let directory = try makeTemporaryDirectory("round-trip")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = EmailSettingsStore(url: directory.appendingPathComponent("email-settings.json"))
        let defaults = try store.load()
        XCTAssertEqual(defaults, EmailConfiguration())
        XCTAssertEqual(defaults.senderAddress, "1509693283@qq.com")
        XCTAssertEqual(defaults.recipientAddress, "1509693283@qq.com")

        var configuration = defaults
        configuration.isEnabled = true
        configuration.senderAddress = "from@qq.com"
        configuration.username = "from@qq.com"
        try store.save(configuration)

        let restored = try store.load()
        XCTAssertEqual(restored, configuration)
        let savedData = try Data(contentsOf: store.url)
        let savedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: savedData) as? [String: Any])
        XCTAssertNil(savedJSON["configuration"])
        XCTAssertNil(savedJSON["deliveryMethod"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("email-settings.json.tmp").path))
        let attributes = try FileManager.default.attributesOfItem(atPath: store.url.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(permissions & 0o777, 0o600)
    }

    func testStoreReadsLegacyTopLevelSMTPConfiguration() throws {
        let directory = try makeTemporaryDirectory("legacy-top-level")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("email-settings.json")
        let legacyJSON = """
        {
          "isEnabled": true,
          "deliveryMethod": "smtp",
          "smtpHost": "smtp.qq.com",
          "smtpPort": 465,
          "security": "tls",
          "username": "1509693283@qq.com",
          "senderAddress": "1509693283@qq.com",
          "recipientAddress": "1509693283@qq.com"
        }
        """
        try Data(legacyJSON.utf8).write(to: url)

        let configuration = try EmailSettingsStore(url: url).load()

        XCTAssertTrue(configuration.isEnabled)
        XCTAssertEqual(configuration.senderAddress, "1509693283@qq.com")
        XCTAssertEqual(configuration.recipientAddress, "1509693283@qq.com")
    }

    func testStoreReadsLegacyMailAppEnvelopeAsQQSMTPConfiguration() throws {
        let directory = try makeTemporaryDirectory("legacy-mail-app-envelope")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("email-settings.json")
        let legacyJSON = """
        {
          "configuration": {
            "isEnabled": true,
            "deliveryMethod": "mailApp",
            "smtpHost": "smtp.qq.com",
            "smtpPort": 465,
            "security": "tls",
            "username": "1509693283@qq.com",
            "senderAddress": "1509693283@qq.com",
            "recipientAddress": "1509693283@qq.com"
          },
          "deliveryMethod": "mailApp"
        }
        """
        try Data(legacyJSON.utf8).write(to: url)

        let configuration = try EmailSettingsStore(url: url).load()

        XCTAssertTrue(configuration.isEnabled)
        XCTAssertEqual(configuration.smtpHost, "smtp.qq.com")
        XCTAssertEqual(configuration.senderAddress, "1509693283@qq.com")
        XCTAssertEqual(configuration.recipientAddress, "1509693283@qq.com")
    }

    func testStoreThrowsForCorruptJSON() throws {
        let directory = try makeTemporaryDirectory("corrupt")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("email-settings.json")
        try Data("{broken".utf8).write(to: url)

        XCTAssertThrowsError(try EmailSettingsStore(url: url).load())
    }

    func testStoreThrowsForMalformedLegacyEnvelope() throws {
        let directory = try makeTemporaryDirectory("malformed-envelope")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("email-settings.json")
        try Data(#"{"configuration": "invalid"}"#.utf8).write(to: url)

        XCTAssertThrowsError(try EmailSettingsStore(url: url).load())
    }

    private func makeTemporaryDirectory(_ suffix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-email-settings-\(suffix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
