import Foundation
import XCTest
@testable import PetCore

final class PetEventDecoderTests: XCTestCase {
    // A payload valid for both protocols ensures routing follows the sender's
    // identity rather than whichever protocol happens to recognize it first.
    private let ambiguousEnvelope = #"{"hook_event_name":"Stop","session_id":"codex-session","turn_id":"turn-1","schema":"magpie.gateway-event.v1","id":"event-1","type":"request.error","conversation":"gateway-session","project":"demo","error":"HTTP 503"}"#
    private let receivedAt = Date(timeIntervalSince1970: 1_000)

    func testSourceHeaderSelectsExactlyOneProtocol() throws {
        let decoder = PetEventDecoder()
        for agent in [nil, "codex"] as [String?] {
            let events = decoder.decode(request(agent: agent))
            XCTAssertEqual(events.count, 1)
            let event = try XCTUnwrap(events.first)
            XCTAssertEqual(event.sessionID, "codex:codex-session")
            XCTAssertEqual(event.kind, .stop)
            XCTAssertEqual(event.dedupeKey, "Stop:turn-1")
        }

        let events = decoder.decode(request(agent: "magpie"))
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.sessionID, "magpie:gateway-session")
        XCTAssertEqual(event.kind, .errorObserved(message: "Magpie 接口请求失败：HTTP 503", tool: nil))
        XCTAssertEqual(event.dedupeKey, "magpie:7:event-1")
    }

    func testExplicitUnsupportedIdentitiesNeverFallBackToPayloadDetection() {
        for agent in ["claude", "opencode", "unknown", "", "Codex", "MAGPIE"] {
            let input = request(agent: agent)
            XCTAssertTrue(PetEventDecoder().decode(input).isEmpty, agent)
            XCTAssertTrue(CodexHookDecoder().decode(input).isEmpty, agent)
            XCTAssertTrue(MagpieGatewayDecoder().decode(input).isEmpty, agent)
        }
    }

    func testDirectMagpieDecoderRequiresMagpieIdentity() {
        let decoder = MagpieGatewayDecoder()
        XCTAssertTrue(decoder.decode(request(agent: nil)).isEmpty)
        XCTAssertTrue(decoder.decode(request(agent: "codex")).isEmpty)
        XCTAssertEqual(decoder.decode(request(agent: "magpie")).count, 1)
    }

    func testCompatibilityEntrypointPreservesAllEventMetadataForEachSource() throws {
        for agent in [nil, "codex", "magpie"] as [String?] {
            var input = request(agent: agent)
            input.headers.merge([
                "x-pet-ts": "1000.25", "x-pet-term": "iTerm.app",
                "x-pet-tsid": "terminal-session", "x-pet-itsid": "iterm-session",
                "x-pet-tmux": "%1", "x-pet-ghostty": "surface-1", "x-pet-ppid": "123"
            ], uniquingKeysWith: { _, new in new })
            let canonical = try XCTUnwrap(PetEventDecoder().decode(input).first)
            let compatibility = try XCTUnwrap(CodexHookDecoder().decode(input).first)
            XCTAssertEqual(compatibility.sessionID, canonical.sessionID)
            XCTAssertEqual(compatibility.kind, canonical.kind)
            XCTAssertEqual(compatibility.seq, canonical.seq)
            XCTAssertEqual(compatibility.cwd, canonical.cwd)
            XCTAssertEqual(compatibility.terminal, canonical.terminal)
            XCTAssertEqual(compatibility.dedupeKey, canonical.dedupeKey)
            XCTAssertEqual(compatibility.receivedAt, canonical.receivedAt)
            XCTAssertEqual(canonical.seq, 1_000_250_000_000)
            XCTAssertEqual(canonical.receivedAt, receivedAt)
            XCTAssertEqual(canonical.terminal, TerminalIdentity(
                termProgram: "iTerm.app", termSessionID: "terminal-session",
                itermSessionID: "iterm-session", tmuxPane: "%1",
                ghosttySurfaceID: "surface-1", pid: 123
            ))
        }
    }

    func testHTTPHeaderNameCasingStillRoutesThroughNormalizedReceiverHeaders() throws {
        let body = Data(ambiguousEnvelope.utf8)
        let head = "POST /event HTTP/1.1\r\nX-PeT-AgEnT: magpie\r\nContent-Length: \(body.count)\r\n\r\n"
        guard case .done(let headers, let parsedBody) = EventReceiver.parse(Data(head.utf8) + body) else {
            return XCTFail("Expected a complete HTTP request")
        }
        let input = HookRequest(headers: headers, body: parsedBody, receivedAt: receivedAt)
        let event = try XCTUnwrap(PetEventDecoder().decode(input).first)
        XCTAssertEqual(event.sessionID, "magpie:gateway-session")
        XCTAssertEqual(CodexHookDecoder().decode(input).first?.sessionID, event.sessionID)
    }

    func testMalformedAndNonObjectBodiesAreIgnoredByEveryEntrypoint() {
        for body in ["", "{", "[]", "null", "123", #""text""#] {
            for agent in [nil, "codex", "magpie"] as [String?] {
                let input = request(agent: agent, body: body)
                XCTAssertTrue(PetEventDecoder().decode(input).isEmpty)
                XCTAssertTrue(CodexHookDecoder().decode(input).isEmpty)
                XCTAssertTrue(MagpieGatewayDecoder().decode(input).isEmpty)
            }
        }
    }

    private func request(agent: String?, body: String? = nil) -> HookRequest {
        HookRequest(headers: agent.map { ["x-pet-agent": $0] } ?? [:],
                    body: Data((body ?? ambiguousEnvelope).utf8), receivedAt: receivedAt)
    }
}
