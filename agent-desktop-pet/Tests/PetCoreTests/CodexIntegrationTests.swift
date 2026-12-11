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
            if event == "SessionEnd" {
                XCTAssertNil(ownHooks.first?["async"])
            } else {
                XCTAssertEqual(ownHooks.first?["async"] as? Bool, true)
            }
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

            for _ in 0..<100 where !FileManager.default.fileExists(atPath: capture.path) {
                Thread.sleep(forTimeInterval: 0.01)
            }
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
        // Curl runs detached, so allow an erroneously launched mock time to write.
        Thread.sleep(forTimeInterval: 0.1)
        for capture in rejectedCaptures {
            XCTAssertFalse(FileManager.default.fileExists(atPath: capture.path))
        }
    }

    func testCodexLifecycleHooksDecodeToUnifiedEvents() throws {
        let decoder = CodexHookDecoder()
        let preTool = try request(body: #"{"hook_event_name":"PreToolUse","session_id":"session-1","turn_id":"turn-1","cwd":"/tmp/project","tool_name":"Bash","tool_input":{"command":"swift test"},"tool_use_id":"tool-1"}"#)
        let permission = try request(body: #"{"hook_event_name":"PermissionRequest","session_id":"session-1","turn_id":"turn-1","cwd":"/tmp/project","tool_name":"Bash","tool_input":{"command":"swift test"}}"#)
        let interrupt = try request(body: #"{"hook_event_name":"Interrupt","session_id":"session-1","turn_id":"turn-1","cwd":"/tmp/project"}"#)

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
    }

    func testFailedPostModelRequestBecomesDeduplicatedMainThreadError() throws {
        let decoder = CodexHookDecoder()
        let failed = try request(body: #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"shared-session","thread_id":"main-thread","turn_id":"turn-7","request_id":"request-2","attempt_number":2,"status":"failed","error":"stream disconnected before completion: provider 503","cwd":"/tmp/project"}"#)

        let event = try XCTUnwrap(decoder.decode(failed).first)
        XCTAssertEqual(event.sessionID, "codex:main-thread", "Use the issuing thread, not the shared session id")
        XCTAssertEqual(event.cwd, "/tmp/project")
        XCTAssertTrue(event.dedupeKey?.contains("request-2") == true)
        XCTAssertTrue(event.dedupeKey?.hasSuffix(":2") == true)
        guard case .errorObserved(let message, nil) = event.kind else {
            return XCTFail("Expected a request failure reminder")
        }
        XCTAssertEqual(message, "Codex 模型请求失败（第 2 次请求尝试失败）：stream disconnected before completion: provider 503")

        let repeated = try XCTUnwrap(decoder.decode(failed).first)
        XCTAssertEqual(repeated.dedupeKey, event.dedupeKey)
    }

    func testPostModelRequestOnlyReportsFailedMainThreadRequestsWithRequiredIdentity() throws {
        let decoder = CodexHookDecoder()
        let ignoredBodies = [
            #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"s","thread_id":"t","turn_id":"u","request_id":"r","attempt_number":1,"status":"completed"}"#,
            #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"s","thread_id":"t","turn_id":"u","request_id":"r","attempt_number":1,"status":"cancelled"}"#,
            #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"s","thread_id":"t","turn_id":"u","request_id":"r","attempt_number":1,"status":"failed","error":"503","agent_id":"agent-1","agent_type":"worker"}"#,
            #"{"hook_event_name":"PostModelRequest","kind":"foreground_compaction","session_id":"s","thread_id":"t","turn_id":"u","request_id":"r","attempt_number":1,"status":"failed","error":"503"}"#,
            #"{"hook_event_name":"PostModelRequest","kind":"background_compaction","session_id":"s","thread_id":"t","turn_id":"u","request_id":"r","attempt_number":1,"status":"failed","error":"503"}"#,
            #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"s","turn_id":"u","request_id":"r","attempt_number":1,"status":"failed","error":"503"}"#,
            #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"s","thread_id":"t","request_id":"r","attempt_number":1,"status":"failed","error":"503"}"#,
            #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"s","thread_id":"t","turn_id":"u","attempt_number":1,"status":"failed","error":"503"}"#,
            #"{"hook_event_name":"PostModelRequest","kind":"sampling","session_id":"s","thread_id":"t","turn_id":"u","request_id":"r","status":"failed","error":"503"}"#
        ]

        for body in ignoredBodies {
            XCTAssertTrue(decoder.decode(try request(body: body)).isEmpty, "Unexpected event from \(body)")
        }
    }

    func testMagpieRequestErrorBecomesDeduplicatedProjectError() throws {
        let decoder = CodexHookDecoder()
        let failed = try request(body: #"{"schema":"magpie.gateway-event.v1","id":"event-42","type":"request.error","time":"2026-12-11T10:15:00Z","conversation":"conversation-hash","project":"agent-desktop-pet","error":{"message":"Selected model is at capacity","detailsAvailable":true},"reason":"response_failed"}"#,
                                 agent: "magpie")

        let event = try XCTUnwrap(decoder.decode(failed).first)
        XCTAssertEqual(event.sessionID, "magpie:conversation-hash")
        XCTAssertEqual(event.cwd, "agent-desktop-pet")
        XCTAssertEqual(event.dedupeKey, "magpie:8:event-42")
        guard case .errorObserved(let message, nil) = event.kind else {
            return XCTFail("Expected a Magpie request failure reminder")
        }
        XCTAssertEqual(message, "Magpie 接口请求失败：Selected model is at capacity")

        let repeated = try XCTUnwrap(decoder.decode(failed).first)
        XCTAssertEqual(repeated.dedupeKey, event.dedupeKey)
    }

    func testMagpieRequestErrorWithoutProjectUsesEventIdentityAndGenericMessage() throws {
        let decoder = CodexHookDecoder()
        let failed = try request(body: #"{"schema":"magpie.gateway-event.v1","id":"event-43","type":"request.error","conversation":"conversation-hash","error":{"detailsAvailable":false}}"#,
                                 agent: "magpie")

        let event = try XCTUnwrap(decoder.decode(failed).first)
        XCTAssertEqual(event.sessionID, "magpie:conversation-hash")
        XCTAssertNil(event.cwd, "Missing project information must remain unknown")
        XCTAssertEqual(event.dedupeKey, "magpie:8:event-43")
        guard case .errorObserved(let message, nil) = event.kind else {
            return XCTFail("Expected a Magpie request failure reminder")
        }
        XCTAssertEqual(message, "Magpie 接口请求失败")
    }

    func testMagpieDecoderAcceptsSchemaInTypeAndRequiresMagpieErrorEvent() throws {
        let decoder = CodexHookDecoder()
        let envelopeInType = try request(body: #"{"type":"magpie.gateway-event.v1","event_type":"request.error","id":"event-44","project":"demo","error":"HTTP 503"}"#,
                                         agent: "magpie")
        let event = try XCTUnwrap(decoder.decode(envelopeInType).first)
        XCTAssertEqual(event.cwd, "demo")
        guard case .errorObserved(let message, nil) = event.kind else {
            return XCTFail("Expected a Magpie request failure reminder")
        }
        XCTAssertEqual(message, "Magpie 接口请求失败：HTTP 503")

        let retry = try request(body: #"{"schema":"magpie.gateway-event.v1","id":"event-45","type":"request.retry","conversation":"conversation-hash","project":"demo","retryCount":2}"#,
                                agent: "magpie")
        let retryEvent = try XCTUnwrap(decoder.decode(retry).first)
        XCTAssertEqual(retryEvent.sessionID, "magpie:conversation-hash")
        XCTAssertEqual(retryEvent.cwd, "demo")
        guard case .retryObserved(let retryMessage) = retryEvent.kind else {
            return XCTFail("Expected a visible retry state")
        }
        XCTAssertEqual(retryMessage, "Magpie 正在重试接口请求（第 2 次尝试）")

        let providerRetry = try request(body: #"{"schema":"magpie.gateway-event.v1","id":"event-46","type":"provider.retry","attempt":3,"provider":{"id":"openai","name":"OpenAI","model":"gpt-x"}}"#,
                                        agent: "magpie")
        let providerEvent = try XCTUnwrap(decoder.decode(providerRetry).first)
        XCTAssertEqual(providerEvent.sessionID, "magpie:event-46", "Use event id if provider events lack conversation identity")
        XCTAssertNil(providerEvent.cwd, "Do not invent project identity")
        guard case .retryObserved(let providerMessage) = providerEvent.kind else {
            return XCTFail("Expected a provider retry state")
        }
        XCTAssertEqual(providerMessage, "Magpie 正在切换提供方重试（第 3 次尝试）：OpenAI / gpt-x")
    }

    func testRetryStateSupersedesPerAttemptErrorAndTimesOutToIdle() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        var machine = SessionMachine(id: "magpie:conversation-1", cwd: "/tmp/demo", now: now)
        let failed = PetEvent(sessionID: "magpie:conversation-1",
                              kind: .errorObserved(message: "HTTP 503", tool: nil),
                              dedupeKey: "magpie:error-1", receivedAt: now)
        _ = machine.apply(failed, rules: StateRules(), now: now)
        XCTAssertTrue(machine.displayInfo.hasPendingError)
        XCTAssertEqual(machine.displayInfo.state, .error)

        let retriedAt = now.addingTimeInterval(2)
        let retry = PetEvent(sessionID: "magpie:conversation-1",
                             kind: .retryObserved(message: "Magpie 正在重试接口请求（第 2 次尝试）"),
                             dedupeKey: "magpie:retry-1", receivedAt: retriedAt)
        _ = machine.apply(retry, rules: StateRules(), now: retriedAt)
        XCTAssertFalse(machine.displayInfo.hasPendingError)
        XCTAssertEqual(machine.displayInfo.state, .retrying)
        XCTAssertEqual(machine.displayInfo.waitingText, "Magpie 正在重试接口请求（第 2 次尝试）")
        XCTAssertEqual(machine.displayInfo.project, "demo")

        _ = machine.tick(rules: StateRules(), now: retriedAt.addingTimeInterval(91))
        XCTAssertEqual(machine.displayInfo.state, .idle)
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
