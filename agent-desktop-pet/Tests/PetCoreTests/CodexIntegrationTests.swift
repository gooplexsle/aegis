import Foundation
import XCTest
@testable import PetCore

final class CodexIntegrationTests: XCTestCase {
    private var temporaryRoot: URL!
    private var paths: PetPaths!

    override func setUpWithError() throws {
        temporaryRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        paths = PetPaths(root: temporaryRoot.appendingPathComponent("ClaudePet", isDirectory: true),
                         codexHome: temporaryRoot.appendingPathComponent("codex", isDirectory: true))
    }

    override func tearDownWithError() throws {
        if let temporaryRoot { try? FileManager.default.removeItem(at: temporaryRoot) }
    }

    func testLegacyAgentListIsIgnoredAndNewConfigStoresOnlyCodexReceiverSettings() throws {
        let legacy = Data(#"{"port":47615,"token":"0123456789abcdef0123456789abcdef","agents":["claude","opencode"]}"#.utf8)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: legacy)
        XCTAssertEqual(decoded.port, 47615)
        XCTAssertEqual(decoded.token, "0123456789abcdef0123456789abcdef")

        let encoded = try JSONEncoder().encode(decoded)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["agents"])
        XCTAssertNotNil(object["port"])
        XCTAssertNotNil(object["token"])
        XCTAssertEqual(try JSONDecoder().decode(AppConfig.self, from: encoded), decoded)
    }

    func testSecureFileCanCreateAndReplaceAFile() throws {
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        let url = temporaryRoot.appendingPathComponent("new-file")
        try SecureFile.write(Data("first".utf8), to: url, mode: 0o600)
        try SecureFile.write(Data("second".utf8), to: url, mode: 0o600)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "second")
    }

    func testCodexInstallIsIdempotentAndUninstallRestoresExistingConfig() throws {
        XCTAssertTrue(CodexHookInstaller.events.contains("PreModelRequest"))
        XCTAssertTrue(CodexHookInstaller.events.contains("PostModelRequest"))
        XCTAssertTrue(CodexHookInstaller.events.contains("SubagentStop"))
        XCTAssertTrue(CodexHookInstaller.events.contains("Stop"))
        XCTAssertEqual(CodexHookInstaller.events, ["PreModelRequest", "PostModelRequest", "SubagentStop", "Stop"])

        try FileManager.default.createDirectory(at: paths.codexHome, withIntermediateDirectories: true)
        let original = Data(#"{"featureFlag":true,"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo keep"}]}]}}"#.utf8)
        try original.write(to: paths.codexHooks)
        let installer = CodexHookInstaller(paths: paths)
        let config = AppConfig(token: String(repeating: "a", count: 64))

        try installer.install(config: config)
        try installer.install(config: config)

        let installed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.codexHooks)) as? [String: Any])
        let hooks = try XCTUnwrap(installed["hooks"] as? [String: Any])
        for event in CodexHookInstaller.events {
            let groups = try XCTUnwrap(hooks[event] as? [[String: Any]])
            let ownHooks = groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
                .filter { ($0["command"] as? String)?.contains(CodexHookInstaller.marker) == true }
            XCTAssertEqual(ownHooks.count, 1, "Expected exactly one PetX hook for \(event)")
            XCTAssertEqual(ownHooks.first?["async"] as? Bool, true)
        }
        XCTAssertEqual(try installer.status(), .installed)

        XCTAssertGreaterThan(try installer.uninstall(), 0)
        XCTAssertEqual(try Data(contentsOf: paths.codexHooks), original)
        XCTAssertEqual(try installer.uninstall(), 0)
        try installer.install(config: config)
        XCTAssertEqual(try installer.status(), .installed)
        XCTAssertGreaterThan(try installer.uninstall(), 0)
        XCTAssertEqual(try Data(contentsOf: paths.codexHooks), original)
    }

    func testCodexHookScriptRequiresExplicitCodexIdentity() throws {
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        let mockCurl = temporaryRoot.appendingPathComponent("curl")
        let hook = temporaryRoot.appendingPathComponent("pet-hook.zsh")
        try Data("""
        #!/bin/zsh
        print -r -- "$@" > "$PET_HOOK_CAPTURE"
        cat >/dev/null
        """.utf8)
            .write(to: mockCurl)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mockCurl.path)
        try Data().write(to: temporaryRoot.appendingPathComponent("curl.cfg"))

        let script = CodexHookScript.script.replacingOccurrences(of: "/usr/bin/curl", with: mockCurl.path)
        try Data(script.utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)

        for (index, commandArguments) in [["codex"], ["--agent", "codex"]].enumerated() {
            let capture = temporaryRoot.appendingPathComponent("curl-arguments-\(index)")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = [hook.path] + commandArguments
            process.environment = ProcessInfo.processInfo.environment.merging(
                ["PET_HOOK_CAPTURE": capture.path], uniquingKeysWith: { _, new in new }
            )
            let input = Pipe()
            process.standardInput = input
            try process.run()
            input.fileHandleForWriting.write(Data(#"{"hook_event_name":"SessionStart"}"#.utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)

            let arguments = try String(contentsOf: capture, encoding: .utf8)
            XCTAssertTrue(arguments.contains("X-Pet-Agent: codex"))
            XCTAssertFalse(arguments.contains("--agent claude"))
        }

        // Older integrations may still invoke the shared script path. The old
        // no-argument form defaulted to Claude, so it must also be rejected.
        let rejectedArguments = [[], ["--agent"], ["--agent", "claude"], ["--agent", "opencode"], ["claude"], ["opencode"]]
        var rejectedCaptures: [URL] = []
        for (index, commandArguments) in rejectedArguments.enumerated() {
            let rejectedCapture = temporaryRoot.appendingPathComponent("rejected-curl-arguments-\(index)")
            rejectedCaptures.append(rejectedCapture)
            let rejected = Process()
            rejected.executableURL = URL(fileURLWithPath: "/bin/zsh")
            rejected.arguments = [hook.path] + commandArguments
            rejected.environment = ProcessInfo.processInfo.environment.merging(
                ["PET_HOOK_CAPTURE": rejectedCapture.path], uniquingKeysWith: { _, new in new }
            )
            rejected.standardInput = FileHandle.nullDevice
            try rejected.run()
            rejected.waitUntilExit()
            XCTAssertEqual(rejected.terminationStatus, 0)
        }
        for capture in rejectedCaptures {
            XCTAssertFalse(FileManager.default.fileExists(atPath: capture.path))
        }
    }

    func testCodexLifecycleHooksDecodeToUnifiedEvents() throws {
        let decoder = CodexHookDecoder()
        let preTool = try request(body: #"{"hook_event_name":"PreToolUse","session_id":"session-1","turn_id":"turn-1","cwd":"/tmp/project","tool_name":"Bash","tool_input":{"command":"swift test"},"tool_use_id":"tool-1"}"#)
        let permission = try request(body: #"{"hook_event_name":"PermissionRequest","session_id":"session-1","turn_id":"turn-1","cwd":"/tmp/project","tool_name":"Bash","tool_input":{"command":"swift test"}}"#)
        let interrupt = try request(body: #"{"hook_event_name":"Interrupt","session_id":"session-1","turn_id":"turn-1","cwd":"/tmp/project"}"#)
        let stop = try request(body: #"{"hook_event_name":"Stop","session_id":"session-1","turn_id":"turn-2","cwd":"/tmp/project"}"#)

        let start = try XCTUnwrap(decoder.decode(preTool).first)
        XCTAssertEqual(start.sessionID, "codex:session-1")
        guard case .toolStart(let startedTool) = start.kind else { return XCTFail("Expected tool start") }
        XCTAssertEqual(startedTool.toolUseID, "tool-1")
        XCTAssertEqual(startedTool.summary, "command: swift test")

        let requested = try XCTUnwrap(decoder.decode(permission).first)
        guard case .permissionRequest(let requestedTool) = requested.kind else {
            return XCTFail("Expected permission request")
        }
        XCTAssertNil(requestedTool.toolUseID)
        XCTAssertEqual(requested.dedupeKey, "PermissionRequest:turn-1:Bash")

        let stopped = try XCTUnwrap(decoder.decode(interrupt).first)
        guard case .interrupt = stopped.kind else { return XCTFail("Expected interrupt") }

        let completed = try XCTUnwrap(decoder.decode(stop).first)
        XCTAssertEqual(completed.sessionID, "codex:session-1")
        guard case .stop = completed.kind else { return XCTFail("Expected completed turn") }
    }

    func testModelRequestHooksDecodeAttemptIdentityAndResult() throws {
        let decoder = CodexHookDecoder()
        let preModelRequest = try request(body: #"{"hook_event_name":"PreModelRequest","kind":"sampling","session_id":"shared-session","thread_id":"thread-1","turn_id":"turn-7","request_id":"request-1","attempt_number":2,"cwd":"/tmp/project"}"#)
        let event = try XCTUnwrap(decoder.decode(preModelRequest).first)
        XCTAssertEqual(event.sessionID, "codex:thread-1")
        XCTAssertEqual(event.cwd, "/tmp/project")
        XCTAssertEqual(event.kind, .modelRequestStart(requestID: "request-1", attempt: 2))

        let postModelRequest = try request(body: #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"shared-session","thread_id":"thread-1","turn_id":"turn-7","request_id":"request-1","attempt_number":2,"status":"failed","error":"provider timeout","cwd":"/tmp/project"}"#)
        let result = try XCTUnwrap(decoder.decode(postModelRequest).first)
        XCTAssertEqual(result.dedupeKey, "PostModelRequest:request-1:2")
        XCTAssertEqual(result.kind, .modelRequestResult(requestID: "request-1", attempt: 2,
                                                        status: "failed", error: "provider timeout"))

        let subagentStart = try request(body: #"{"hook_event_name":"PreModelRequest","kind":"sampling","session_id":"parent-session","thread_id":"child-thread","request_id":"child-request","attempt_number":1,"agent_id":"agent-1","agent_type":"worker"}"#)
        let subagentResult = try request(body: #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"parent-session","thread_id":"child-thread","request_id":"child-request","attempt_number":1,"status":"failed","agent_id":"agent-1","agent_type":"worker"}"#)
        XCTAssertTrue(decoder.decode(subagentStart).isEmpty)
        XCTAssertTrue(decoder.decode(subagentResult).isEmpty)
    }

    func testSubagentStartAndCompactionHooksDecode() throws {
        let decoder = CodexHookDecoder()
        let start = try request(body: #"{"hook_event_name":"SubagentStart","session_id":"thread-1","turn_id":"turn-7","agent_id":"agent-1","agent_type":"worker"}"#)
        XCTAssertEqual(decoder.decode(start).first?.kind, .subagentStart(agentID: "agent-1", agentType: "worker"))

        let preCompact = try request(body: #"{"hook_event_name":"PreCompact","session_id":"thread-1","turn_id":"turn-7","trigger":"auto"}"#)
        XCTAssertEqual(decoder.decode(preCompact).first?.kind, .compactStart(trigger: "auto"))
        let postCompact = try request(body: #"{"hook_event_name":"PostCompact","session_id":"thread-1","turn_id":"turn-7","trigger":"auto"}"#)
        XCTAssertEqual(decoder.decode(postCompact).first?.kind, .compactEnd(trigger: "auto"))
    }

    func testSubagentStopAlertsOnlyWhenTheFinalMessageExplicitlyReportsFailure() throws {
        let decoder = CodexHookDecoder()
        let failed = try request(body: #"{"hook_event_name":"SubagentStop","session_id":"parent-thread","turn_id":"turn-9","agent_id":"agent-2","agent_type":"worker","last_assistant_message":"Error: unable to complete the requested change","cwd":"/tmp/project"}"#)
        let event = try XCTUnwrap(decoder.decode(failed).first)
        XCTAssertEqual(event.sessionID, "codex:parent-thread")
        XCTAssertEqual(event.cwd, "/tmp/project")
        XCTAssertEqual(event.dedupeKey, "codex-subagent-stop:13:parent-thread:6:turn-9:7:agent-2")
        guard case .subagentStop(let agentID, let agentType, let message) = event.kind else {
            return XCTFail("Expected a subagent failure reminder")
        }
        XCTAssertEqual(agentID, "agent-2")
        XCTAssertEqual(agentType, "worker")
        XCTAssertTrue(message?.contains("worker") == true)

        let completed = try request(body: #"{"hook_event_name":"SubagentStop","session_id":"parent-thread","turn_id":"turn-9","agent_id":"agent-3","agent_type":"worker","last_assistant_message":"Finished the requested change."}"#)
        XCTAssertEqual(decoder.decode(completed).first?.kind,
                       .subagentStop(agentID: "agent-3", agentType: "worker", failure: nil))

        let structuredFailure = try request(body: #"{"hook_event_name":"SubagentStop","session_id":"parent-thread","turn_id":"turn-9","agent_id":"agent-4","agent_type":"worker","status":"failed"}"#)
        XCTAssertEqual(decoder.decode(structuredFailure).count, 1)
    }

    func testDecoderAcceptsHeaderlessCodexPayloadAndRejectsOtherAgentHeaders() throws {
        let body = Data(#"{"hook_event_name":"SessionStart","session_id":"s1"}"#.utf8)
        let decoder = CodexHookDecoder()
        let headerless = HookRequest(headers: [:], body: body, receivedAt: Date())
        XCTAssertEqual(decoder.decode(headerless).first?.sessionID, "codex:s1")

        for agent in ["claude", "opencode", "unknown"] {
            let request = HookRequest(headers: ["x-pet-agent": agent], body: body, receivedAt: Date())
            XCTAssertTrue(decoder.decode(request).isEmpty)
        }
    }

    private func request(body: String, agent: String = "codex") throws -> HookRequest {
        HookRequest(headers: ["x-pet-agent": agent], body: Data(body.utf8), receivedAt: Date())
    }
}
