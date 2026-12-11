import Foundation
import XCTest
import PetCore
@testable import PetUI

@MainActor
final class EventListeningCoordinatorTests: XCTestCase {
    func testStartsOnceAndInstallsHooksWithTheBoundPort() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()

        coordinator.start()
        coordinator.start()
        await eventually { backend.installed.count == 1 && backend.monitorStarts == 1 }
        await coordinator.shutdown()

        XCTAssertEqual(backend.configLoads, 1)
        XCTAssertEqual(backend.receiverTokens, [backend.config.token])
        XCTAssertEqual(backend.requestedPorts, [backend.config.port])
        XCTAssertEqual(backend.saved.map(\.port), [backend.boundPort])
        XCTAssertEqual(backend.installed, backend.saved)
        XCTAssertEqual(backend.statuses.last, .init(text: "正在监听 Codex / Magpie", isError: false))
        XCTAssertEqual(backend.monitorStops, 1)
        XCTAssertEqual(backend.receiverStops, 1)
    }

    func testConfigurationFailureStillStartsSupplementalMonitor() async {
        let backend = ListeningBackend()
        backend.loadError = ListeningFixtureError("broken configuration")
        let coordinator = backend.makeCoordinator()

        coordinator.start()
        await eventually { backend.monitorStarts == 1 && !backend.notices.isEmpty }
        await coordinator.shutdown()

        XCTAssertTrue(backend.receiverTokens.isEmpty)
        XCTAssertTrue(backend.installed.isEmpty)
        XCTAssertEqual(backend.statuses.last?.isError, true)
        XCTAssertTrue(backend.statuses.last?.text.contains("无法读取监听配置：broken configuration") == true)
        XCTAssertEqual(backend.notices.last ?? nil, backend.statuses.last?.text)
        XCTAssertEqual(backend.monitorStops, 1)
    }

    func testBindingFailureDoesNotSaveOrInstallHooks() async {
        let backend = ListeningBackend()
        backend.bindError = ListeningFixtureError("ports occupied")
        let coordinator = backend.makeCoordinator()

        coordinator.start()
        await eventually {
            backend.statuses.last?.isError == true && !backend.notices.isEmpty && backend.monitorStarts == 1
        }
        await coordinator.shutdown()

        XCTAssertTrue(backend.saved.isEmpty)
        XCTAssertTrue(backend.installed.isEmpty)
        XCTAssertTrue(backend.statuses.last?.text.contains("本地监听启动失败：ports occupied") == true)
        XCTAssertEqual(backend.monitorStarts, 1)
        XCTAssertEqual(backend.monitorStops, 1)
    }

    func testSavingFailureDoesNotInstallHooks() async {
        let backend = ListeningBackend()
        backend.saveError = ListeningFixtureError("disk unavailable")
        let coordinator = backend.makeCoordinator()

        coordinator.start()
        await eventually { backend.statuses.last?.isError == true }
        await coordinator.shutdown()

        XCTAssertTrue(backend.saved.isEmpty)
        XCTAssertTrue(backend.installed.isEmpty)
        XCTAssertTrue(backend.statuses.last?.text.contains("disk unavailable") == true)
        XCTAssertFalse(backend.receiverIsRunning)
    }

    func testHookFailureRemainsAfterMonitorIssueRecovers() async {
        let backend = ListeningBackend()
        backend.hookError = ListeningFixtureError("hook file locked")
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { backend.statuses.last?.text.contains("hook file locked") == true }

        backend.monitorIssue?("database unavailable")
        await eventually { backend.statuses.last?.text.contains("database unavailable") == true }
        backend.monitorIssue?(nil)
        await eventually { backend.statuses.last?.text.contains("database unavailable") == false }
        await coordinator.shutdown()

        XCTAssertEqual(backend.saved.map(\.port), [backend.boundPort])
        XCTAssertEqual(backend.statuses.last?.isError, true)
        XCTAssertEqual(backend.statuses.last?.text, "Codex hook 配置失败：hook file locked")
    }

    func testMonitorRecoveryClearsOnlyItsOwnSystemNotice() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { backend.statuses.last?.text == "正在监听 Codex / Magpie" && backend.notices.count == 1 }

        backend.monitorIssue?("database unavailable")
        await eventually { (backend.notices.last ?? nil) == "database unavailable" }
        XCTAssertEqual(backend.statuses.last, .init(text: "database unavailable", isError: true))
        backend.monitorIssue?(nil)
        await eventually { backend.notices.count == 3 }
        await coordinator.shutdown()

        XCTAssertEqual(backend.notices, [nil, "database unavailable", nil])
        XCTAssertEqual(backend.statuses.last, .init(text: "正在监听 Codex / Magpie", isError: false))
    }

    func testSystemNoticesCannotOvertakeAnEarlierPublication() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { backend.notices.count == 1 }
        let publicationGate = ListeningGate()
        backend.nextNoticeGate = publicationGate

        backend.monitorIssue?("first issue")
        await eventually { publicationGate.isWaiting }
        backend.monitorIssue?("second issue")
        await eventually { backend.statuses.last?.text == "second issue" }
        backend.monitorIssue?(nil)
        await eventually { backend.statuses.last?.text == "正在监听 Codex / Magpie" }
        XCTAssertEqual(backend.notices, [nil])

        publicationGate.release()
        await eventually { backend.notices.count == 4 }
        await coordinator.shutdown()

        XCTAssertEqual(backend.notices, [nil, "first issue", "second issue", nil])
    }

    func testShutdownIsIdempotentAndPreventsRestart() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { backend.installed.count == 1 && backend.monitorStarts == 1 }

        async let first: Void = coordinator.shutdown()
        async let second: Void = coordinator.shutdown()
        _ = await (first, second)
        await coordinator.shutdown()
        coordinator.start()

        XCTAssertEqual(backend.configLoads, 1)
        XCTAssertEqual(backend.receiverStops, 1)
        XCTAssertEqual(backend.monitorStops, 1)
        XCTAssertFalse(backend.receiverIsRunning)
    }

    func testShutdownDuringBindingClosesALateSuccessfulReceiver() async {
        let backend = ListeningBackend()
        backend.holdReceiverStart = true
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { backend.receiverContinuation != nil && backend.monitorStarts == 1 }
        let statusCount = backend.statuses.count

        let shutdown = Task { await coordinator.shutdown() }
        await eventually { backend.receiverStops == 1 }
        // This fake deliberately ignores cancellation and becomes ready late.
        backend.completeReceiverStart()
        await shutdown.value

        XCTAssertTrue(backend.saved.isEmpty)
        XCTAssertTrue(backend.installed.isEmpty)
        XCTAssertEqual(backend.statuses.count, statusCount)
        XCTAssertEqual(backend.receiverStops, 2)
        XCTAssertEqual(backend.monitorStops, 1)
        XCTAssertFalse(backend.receiverIsRunning)
    }

    func testShutdownJoinsAnAlreadyStartingMonitor() async {
        let backend = ListeningBackend()
        let monitorGate = ListeningGate()
        backend.monitorStartGate = monitorGate
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { monitorGate.isWaiting && backend.installed.count == 1 }

        let shutdown = Task { await coordinator.shutdown() }
        await eventually { backend.receiverStops == 1 }
        XCTAssertEqual(backend.monitorStops, 0)
        monitorGate.release()
        await shutdown.value

        XCTAssertEqual(backend.monitorStarts, 1)
        XCTAssertEqual(backend.monitorStops, 1)
    }

    func testLateMonitorCallbacksAfterShutdownCannotSendEventsOrNotices() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { backend.installed.count == 1 && backend.notices.count == 1 }
        let sendEvent = backend.monitorEvent
        let sendIssue = backend.monitorIssue
        let event = PetEvent(sessionID: "codex:fixture", seq: 1, kind: .sessionStart, cwd: "/fixture")
        sendEvent?(event)
        await eventually { backend.events.values.count == 1 }
        await coordinator.shutdown()
        let statusCount = backend.statuses.count
        let notices = backend.notices

        sendEvent?(event)
        sendIssue?("late database issue")
        sendIssue?(nil)
        await drainCallbacks()

        XCTAssertEqual(backend.events.values.count, 1)
        XCTAssertEqual(backend.statuses.count, statusCount)
        XCTAssertEqual(backend.notices, notices)
    }

    func testShutdownDiscardsQueuedNoticesAndDrainsTheInFlightPublication() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { backend.notices.count == 1 }
        let publicationGate = ListeningGate()
        backend.nextNoticeGate = publicationGate
        backend.monitorIssue?("in flight")
        await eventually { publicationGate.isWaiting }
        backend.monitorIssue?("queued")
        await eventually { backend.statuses.last?.text == "queued" }

        let shutdown = Task { await coordinator.shutdown() }
        await eventually { backend.receiverStops == 1 }
        publicationGate.release()
        await shutdown.value

        XCTAssertEqual(backend.notices, [nil, "in flight"])
        XCTAssertEqual(backend.monitorStops, 1)
    }

    func testShutdownBeforeStartDoesNotCreateResources() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()

        await coordinator.shutdown()
        coordinator.start()

        XCTAssertEqual(backend.configLoads, 0)
        XCTAssertTrue(backend.receiverTokens.isEmpty)
        XCTAssertEqual(backend.monitorStarts, 0)
        XCTAssertTrue(backend.statuses.isEmpty)
    }

    func testImmediateShutdownDoesNotStartQueuedResources() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()

        coordinator.start()
        await coordinator.shutdown()

        XCTAssertTrue(backend.requestedPorts.isEmpty)
        XCTAssertEqual(backend.monitorStarts, 0)
        XCTAssertTrue(backend.saved.isEmpty)
        XCTAssertTrue(backend.installed.isEmpty)
        XCTAssertFalse(backend.receiverIsRunning)
    }

    private func eventually(file: StaticString = #filePath, line: UInt = #line,
                            _ predicate: () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !predicate(), clock.now < deadline { await Task.yield() }
        XCTAssertTrue(predicate(), "Expected lifecycle work did not complete", file: file, line: line)
    }

    private func drainCallbacks() async {
        // The production callbacks enqueue MainActor work. Yield without touching
        // sockets or clocks so those already-enqueued callbacks can be processed.
        for _ in 0..<20 { await Task.yield() }
    }
}

@MainActor
private final class ListeningBackend {
    let config = AppConfig(port: 47000, token: String(repeating: "a", count: 64))
    let boundPort: UInt16 = 47003
    let events = ListeningEvents()
    var loadError: Error?
    var bindError: Error?
    var saveError: Error?
    var hookError: Error?
    var configLoads = 0
    var receiverTokens: [String] = []
    var requestedPorts: [UInt16] = []
    var saved: [AppConfig] = []
    var installed: [AppConfig] = []
    var statuses: [EventListeningCoordinator.Status] = []
    var notices: [String?] = []
    var receiverStops = 0
    var receiverIsRunning = false
    var holdReceiverStart = false
    var receiverContinuation: CheckedContinuation<UInt16, Error>?
    var monitorStarts = 0
    var monitorStops = 0
    var monitorEvent: (@Sendable (PetEvent) -> Void)?
    var monitorIssue: (@Sendable (String?) -> Void)?
    var monitorStartGate: ListeningGate?
    var nextNoticeGate: ListeningGate?

    func makeCoordinator() -> EventListeningCoordinator {
        let events = self.events
        let dependencies = EventListeningCoordinator.Dependencies(
            loadConfig: { [self] in
                configLoads += 1
                if let loadError { throw loadError }
                return config
            },
            saveConfig: { [self] config in
                if let saveError { throw saveError }
                saved.append(config)
            },
            installHooks: { [self] config in
                if let hookError { throw hookError }
                installed.append(config)
            },
            makeReceiver: { [self] token, _ in
                receiverTokens.append(token)
                return .init(start: { [self] port in
                    requestedPorts.append(port)
                    if let bindError { throw bindError }
                    let result: UInt16
                    if holdReceiverStart {
                        result = try await withCheckedThrowingContinuation { receiverContinuation = $0 }
                    } else {
                        result = boundPort
                    }
                    receiverIsRunning = true
                    return result
                }, stop: { [self] in
                    receiverStops += 1
                    receiverIsRunning = false
                })
            },
            makeMonitor: { [self] onEvent, onIssue in
                monitorEvent = onEvent
                monitorIssue = onIssue
                return .init(start: { [self] in
                    monitorStarts += 1
                    await monitorStartGate?.wait()
                }, stop: { [self] in
                    monitorStops += 1
                    monitorIssue?(nil)
                })
            },
            sendEvent: { events.append($0) },
            publishNotice: { [self] notice in
                let gate = nextNoticeGate
                nextNoticeGate = nil
                await gate?.wait()
                notices.append(notice)
            }
        )
        return EventListeningCoordinator(dependencies: dependencies) { [self] in statuses.append($0) }
    }

    func completeReceiverStart() {
        let continuation = receiverContinuation
        receiverContinuation = nil
        continuation?.resume(returning: boundPort)
    }
}

@MainActor
private final class ListeningGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }

    func wait() async {
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        let waiting = continuation
        continuation = nil
        waiting?.resume()
    }
}

private final class ListeningEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [PetEvent] = []

    func append(_ event: PetEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var values: [PetEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private struct ListeningFixtureError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
