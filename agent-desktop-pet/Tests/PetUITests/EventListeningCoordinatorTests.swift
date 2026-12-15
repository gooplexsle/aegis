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
        await eventually { backend.installed.count == 1 }
        await coordinator.shutdown()

        XCTAssertEqual(backend.configLoads, 1)
        XCTAssertEqual(backend.receiverTokens, [backend.config.token])
        XCTAssertEqual(backend.requestedPorts, [backend.config.port])
        XCTAssertEqual(backend.saved.map(\.port), [backend.boundPort])
        XCTAssertEqual(backend.installed, backend.saved)
        XCTAssertEqual(backend.statuses.last, .init(text: "正在监听 Codex hooks", isError: false))
        XCTAssertEqual(backend.receiverStops, 1)
    }

    func testConfigurationFailurePublishesNoticeWithoutStartingReceiver() async {
        let backend = ListeningBackend()
        backend.loadError = ListeningFixtureError("broken configuration")
        let coordinator = backend.makeCoordinator()

        coordinator.start()
        await eventually { !backend.notices.isEmpty }
        await coordinator.shutdown()

        XCTAssertTrue(backend.receiverTokens.isEmpty)
        XCTAssertTrue(backend.installed.isEmpty)
        XCTAssertEqual(backend.statuses.last?.isError, true)
        XCTAssertTrue(backend.statuses.last?.text.contains("无法读取监听配置：broken configuration") == true)
        XCTAssertEqual(backend.notices.last ?? nil, backend.statuses.last?.text)
    }

    func testBindingFailureDoesNotSaveOrInstallHooks() async {
        let backend = ListeningBackend()
        backend.bindError = ListeningFixtureError("ports occupied")
        let coordinator = backend.makeCoordinator()

        coordinator.start()
        await eventually {
            backend.statuses.last?.isError == true && !backend.notices.isEmpty
        }
        await coordinator.shutdown()

        XCTAssertTrue(backend.saved.isEmpty)
        XCTAssertTrue(backend.installed.isEmpty)
        XCTAssertTrue(backend.statuses.last?.text.contains("本地监听启动失败：ports occupied") == true)
    }

    func testSavingFailureStopsReceiverAndDoesNotInstallHooks() async {
        let backend = ListeningBackend()
        backend.saveError = ListeningFixtureError("disk unavailable")
        let coordinator = backend.makeCoordinator()

        coordinator.start()
        await eventually { backend.statuses.last?.isError == true && backend.receiverStops == 1 }
        await coordinator.shutdown()

        XCTAssertTrue(backend.saved.isEmpty)
        XCTAssertTrue(backend.installed.isEmpty)
        XCTAssertEqual(backend.statuses.last?.text, "无法保存监听配置：disk unavailable")
        XCTAssertEqual(backend.receiverStops, 1, "A receiver without persisted bound-port config must stop immediately")
        XCTAssertFalse(backend.receiverIsRunning)
    }

    func testHookFailureRemainsVisibleAfterReceiverStarts() async {
        let backend = ListeningBackend()
        backend.hookError = ListeningFixtureError("hook file locked")
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { backend.statuses.last?.text.contains("hook file locked") == true }

        await coordinator.shutdown()

        XCTAssertEqual(backend.saved.map(\.port), [backend.boundPort])
        XCTAssertEqual(backend.statuses.last?.isError, true)
        XCTAssertEqual(backend.statuses.last?.text, "Codex hook 配置失败：hook file locked")
    }

    func testShutdownIsIdempotentAndPreventsRestart() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { backend.installed.count == 1 }

        async let first: Void = coordinator.shutdown()
        async let second: Void = coordinator.shutdown()
        _ = await (first, second)
        await coordinator.shutdown()
        coordinator.start()

        XCTAssertEqual(backend.configLoads, 1)
        XCTAssertEqual(backend.receiverStops, 1)
        XCTAssertFalse(backend.receiverIsRunning)
    }

    func testShutdownDuringBindingClosesALateSuccessfulReceiver() async {
        let backend = ListeningBackend()
        backend.holdReceiverStart = true
        let coordinator = backend.makeCoordinator()
        coordinator.start()
        await eventually { backend.receiverContinuation != nil }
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
        XCTAssertFalse(backend.receiverIsRunning)
    }

    func testShutdownBeforeStartDoesNotCreateResources() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()

        await coordinator.shutdown()
        coordinator.start()

        XCTAssertEqual(backend.configLoads, 0)
        XCTAssertTrue(backend.receiverTokens.isEmpty)
        XCTAssertTrue(backend.statuses.isEmpty)
    }

    func testImmediateShutdownDoesNotStartQueuedResources() async {
        let backend = ListeningBackend()
        let coordinator = backend.makeCoordinator()

        coordinator.start()
        await coordinator.shutdown()

        XCTAssertTrue(backend.requestedPorts.isEmpty)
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
            sendEvent: { events.append($0) },
            publishNotice: { [self] notice in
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
