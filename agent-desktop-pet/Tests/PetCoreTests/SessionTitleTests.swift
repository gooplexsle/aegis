import Foundation
import XCTest
@testable import PetCore

final class SessionTitleTests: XCTestCase {
    func testStopResolvesExactSessionIndexIDAndPersistsTitleEndToEnd() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexURL = directory.appendingPathComponent("session_index.jsonl")
        let rows = [
            #"{"id":"thread-12","thread_name":"wrong similar id"}"#,
            "not-json",
            #"{"id":"thread-1","thread_name":"  Codex 会话标题  ","updated_at":"2026-12-22T00:00:00Z"}"#,
            #"{"id":"thread-10","thread_name":"another session"}"#
        ].joined(separator: String(UnicodeScalar(10)!))
        try Data(rows.utf8).write(to: indexURL)

        let request = HookRequest(headers: ["x-pet-agent": "codex"],
                                  body: Data(#"{"hook_event_name":"Stop","session_id":"thread-1","turn_id":"turn-1"}"#.utf8),
                                  receivedAt: Date(timeIntervalSince1970: 100))
        let event = try XCTUnwrap(PetEventDecoder(sessionIndexURL: indexURL).decode(request).first)
        XCTAssertEqual(event.sessionID, "codex:thread-1")
        XCTAssertEqual(event.title, "Codex 会话标题")

        let store = StateStore()
        await store.ingest(event)
        let snapshot = await store.current
        XCTAssertEqual(snapshot.primary?.title, "Codex 会话标题")
        XCTAssertEqual(snapshot.completionRecords.first?.title, "Codex 会话标题")
        XCTAssertEqual(snapshot.completionRecords.first?.sessionID, "codex:thread-1")
    }

    func testMissingMalformedAndEmptyIndexTitlesFallBackToNil() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexURL = directory.appendingPathComponent("session_index.jsonl")
        let decoder = PetEventDecoder(sessionIndexURL: indexURL)
        XCTAssertNil(try stopEvent(using: decoder).title, "A missing index is optional")

        let rows = [
            "{broken",
            #"{"id":"other-session","thread_name":"unrelated"}"#,
            #"{"id":"thread-1","thread_name":"  "}"#,
            #"{"id":"thread-1","thread_name":17}"#
        ].joined(separator: String(UnicodeScalar(10)!))
        try Data(rows.utf8).write(to: indexURL)
        XCTAssertNil(try stopEvent(using: decoder).title)
    }

    func testNonStopDoesNotResolveOrAttachSessionTitle() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexURL = directory.appendingPathComponent("session_index.jsonl")
        try Data(#"{"id":"thread-1","thread_name":"title"}"#.utf8).write(to: indexURL)
        let request = HookRequest(headers: [:],
                                  body: Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"thread-1"}"#.utf8),
                                  receivedAt: Date())
        let event = try XCTUnwrap(PetEventDecoder(sessionIndexURL: indexURL).decode(request).first)
        XCTAssertNil(event.title)
    }

    func testOldCompletionHistoryJSONDecodesWithoutTitle() throws {
        let original = CompletionHistoryRecord(sessionID: "codex:thread-1", project: "project",
                                                completedAt: Date(timeIntervalSince1970: 100))
        let encoded = try JSONEncoder().encode(original)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "title")
        let oldData = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(CompletionHistoryRecord.self, from: oldData)
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.sessionID, original.sessionID)
        XCTAssertNil(decoded.title)
    }

    private func stopEvent(using decoder: PetEventDecoder) throws -> PetEvent {
        let request = HookRequest(headers: [:],
                                  body: Data(#"{"hook_event_name":"Stop","session_id":"thread-1","turn_id":"turn-1"}"#.utf8),
                                  receivedAt: Date())
        return try XCTUnwrap(decoder.decode(request).first)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
