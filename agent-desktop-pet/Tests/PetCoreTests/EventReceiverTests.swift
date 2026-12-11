import Foundation
import XCTest
@testable import PetCore

final class EventReceiverTests: XCTestCase {
    func testReadyReceiverStopsAndLateCallbacksCannotRestoreItsPort() async {
        let fixture = ReceiverLifecycleFixture(listenerCount: 2)
        let start = fixture.start()
        defer { start.task.cancel(); fixture.receiver.stop() }
        await fulfillment(of: [fixture.listeners[0].started], timeout: 2)
        fixture.listeners[0].emit(.ready)
        await fulfillment(of: [start.capture.completed], timeout: 2)
        XCTAssertEqual(start.capture.outcome, .port(55_000))
        XCTAssertEqual(fixture.receiver.port, 55_000)

        fixture.receiver.stop()
        await fixture.drain()
        XCTAssertEqual(fixture.receiver.port, 0)
        XCTAssertEqual(fixture.listeners[0].cancelCount, 1)
        fixture.listeners[0].emit(.ready)
        fixture.listeners[0].emit(.unavailable)
        fixture.listeners[0].emit(.cancelled)
        await fixture.drain()
        XCTAssertEqual(fixture.receiver.port, 0)
        XCTAssertEqual(fixture.factory.attemptedPorts, [55_000])

        let restarted = fixture.start(preferred: 56_000)
        defer { restarted.task.cancel() }
        await fulfillment(of: [fixture.listeners[1].started], timeout: 2)
        fixture.listeners[1].emit(.ready)
        await fulfillment(of: [restarted.capture.completed], timeout: 2)
        XCTAssertEqual(restarted.capture.outcome, .port(56_000))
        XCTAssertEqual(fixture.receiver.port, 56_000)
    }

    func testStopDuringBindingCancelsStartAndAllowsRestart() async {
        let fixture = ReceiverLifecycleFixture(listenerCount: 2)
        let first = fixture.start()
        defer { first.task.cancel(); fixture.receiver.stop() }
        await fulfillment(of: [fixture.listeners[0].started], timeout: 2)
        fixture.receiver.stop()
        await fulfillment(of: [first.capture.completed], timeout: 2)
        XCTAssertEqual(first.capture.outcome, .cancelled)
        XCTAssertEqual(fixture.listeners[0].cancelCount, 1)

        let second = fixture.start()
        defer { second.task.cancel() }
        await fulfillment(of: [fixture.listeners[1].started], timeout: 2)
        // The old candidate may report ready or cancellation after the restart.
        fixture.listeners[0].emit(.ready)
        fixture.listeners[0].emit(.cancelled)
        fixture.listeners[1].emit(.ready)
        await fulfillment(of: [second.capture.completed], timeout: 2)
        XCTAssertEqual(second.capture.outcome, .port(55_000))
        XCTAssertEqual(fixture.receiver.port, 55_000)
        XCTAssertEqual(fixture.listeners[1].cancelCount, 0)
        XCTAssertEqual(fixture.factory.attemptedPorts, [55_000, 55_000])
    }

    func testCancellingStartTaskCancelsCandidateWithoutTryingAnotherPort() async {
        let fixture = ReceiverLifecycleFixture(listenerCount: 1)
        let start = fixture.start()
        defer { fixture.receiver.stop() }
        await fulfillment(of: [fixture.listeners[0].started], timeout: 2)
        start.task.cancel()
        await fulfillment(of: [start.capture.completed], timeout: 2)
        fixture.listeners[0].emit(.unavailable)
        fixture.listeners[0].emit(.ready)
        fixture.listeners[0].emit(.cancelled)
        await fixture.drain()
        XCTAssertEqual(start.capture.outcome, .cancelled)
        XCTAssertEqual(fixture.receiver.port, 0)
        XCTAssertEqual(fixture.listeners[0].cancelCount, 1)
        XCTAssertEqual(fixture.factory.attemptedPorts, [55_000])
    }

    func testCancellationBeforeQueuedStartDoesNotCreateAListener() async {
        let fixture = ReceiverLifecycleFixture(listenerCount: 1)
        fixture.queue.suspend()
        let start = fixture.start()
        start.task.cancel()
        fixture.queue.resume()
        defer { fixture.receiver.stop() }
        await fulfillment(of: [start.capture.completed], timeout: 2)
        await fixture.drain()
        XCTAssertEqual(start.capture.outcome, .cancelled)
        XCTAssertEqual(fixture.factory.attemptedPorts, [])
        XCTAssertEqual(fixture.receiver.port, 0)
    }

    func testCancellingDuringPortFallbackDoesNotAdvanceToAnotherPort() async {
        let fixture = ReceiverLifecycleFixture(listenerCount: 2)
        let start = fixture.start(attempts: 3)
        defer { fixture.receiver.stop() }
        await fulfillment(of: [fixture.listeners[0].started], timeout: 2)
        fixture.listeners[0].emit(.unavailable)
        await fulfillment(of: [fixture.listeners[1].started], timeout: 2)
        start.task.cancel()
        await fulfillment(of: [start.capture.completed], timeout: 2)
        fixture.listeners[1].emit(.unavailable)
        fixture.listeners[1].emit(.ready)
        await fixture.drain()
        XCTAssertEqual(start.capture.outcome, .cancelled)
        XCTAssertEqual(fixture.listeners.map(\.cancelCount), [1, 1])
        XCTAssertEqual(fixture.factory.attemptedPorts, [55_000, 55_001])
        XCTAssertEqual(fixture.receiver.port, 0)
    }

    func testListenerCancellationBeforeReadyCompletesPendingStart() async {
        let fixture = ReceiverLifecycleFixture(listenerCount: 1)
        let start = fixture.start()
        defer { start.task.cancel(); fixture.receiver.stop() }
        await fulfillment(of: [fixture.listeners[0].started], timeout: 2)
        fixture.listeners[0].emit(.cancelled)
        await fulfillment(of: [start.capture.completed], timeout: 2)
        fixture.listeners[0].emit(.ready)
        fixture.listeners[0].emit(.cancelled)
        await fixture.drain()
        XCTAssertEqual(start.capture.outcome, .cancelled)
        XCTAssertEqual(fixture.receiver.port, 0)
        XCTAssertEqual(fixture.factory.attemptedPorts, [55_000])
    }

    func testUnavailablePortFallsBackAndOldCandidateCannotCancelTheNewBinding() async {
        let fixture = ReceiverLifecycleFixture(listenerCount: 2)
        let start = fixture.start(attempts: 2)
        defer { start.task.cancel(); fixture.receiver.stop() }
        await fulfillment(of: [fixture.listeners[0].started], timeout: 2)
        fixture.listeners[0].emit(.unavailable)
        await fulfillment(of: [fixture.listeners[1].started], timeout: 2)
        XCTAssertEqual(fixture.listeners[0].cancelCount, 1)
        fixture.listeners[0].emit(.ready)
        fixture.listeners[0].emit(.cancelled)
        fixture.listeners[1].emit(.ready)
        await fulfillment(of: [start.capture.completed], timeout: 2)
        XCTAssertEqual(start.capture.outcome, .port(55_001))
        XCTAssertEqual(fixture.receiver.port, 55_001)
        XCTAssertEqual(fixture.listeners[1].cancelCount, 0)
        XCTAssertEqual(fixture.factory.attemptedPorts, [55_000, 55_001])
    }

    func testExhaustedPortsFinishOnceAndDoNotReactToLateReady() async {
        let fixture = ReceiverLifecycleFixture(listenerCount: 2)
        let start = fixture.start(attempts: 2)
        defer { start.task.cancel(); fixture.receiver.stop() }
        await fulfillment(of: [fixture.listeners[0].started], timeout: 2)
        fixture.listeners[0].emit(.unavailable)
        await fulfillment(of: [fixture.listeners[1].started], timeout: 2)
        fixture.listeners[1].emit(.unavailable)
        await fulfillment(of: [start.capture.completed], timeout: 2)
        fixture.listeners[0].emit(.ready)
        fixture.listeners[1].emit(.ready)
        fixture.listeners[1].emit(.cancelled)
        await fixture.drain()
        XCTAssertEqual(start.capture.outcome, .portsBusy(55_000, 55_001))
        XCTAssertEqual(fixture.receiver.port, 0)
        XCTAssertEqual(fixture.listeners.map(\.cancelCount), [1, 1])
    }

    func testNewStartReplacesAnUnfinishedRunWithoutLeakingItsContinuation() async {
        let fixture = ReceiverLifecycleFixture(listenerCount: 2)
        let first = fixture.start()
        defer { first.task.cancel(); fixture.receiver.stop() }
        await fulfillment(of: [fixture.listeners[0].started], timeout: 2)
        let second = fixture.start(preferred: 56_000)
        defer { second.task.cancel() }
        await fulfillment(of: [first.capture.completed, fixture.listeners[1].started], timeout: 2)
        XCTAssertEqual(first.capture.outcome, .cancelled)
        fixture.listeners[0].emit(.ready)
        fixture.listeners[1].emit(.ready)
        await fulfillment(of: [second.capture.completed], timeout: 2)
        XCTAssertEqual(second.capture.outcome, .port(56_000))
        XCTAssertEqual(fixture.receiver.port, 56_000)
        XCTAssertEqual(fixture.listeners[0].cancelCount, 1)
    }

    func testMagpiePostIsAuthorizedRoutedAndAcknowledged() async throws {
        let token = String(repeating: "a", count: 64)
        let capture = DecodedEventCapture()
        let decoder = CodexHookDecoder()
        let receiver = EventReceiver(token: token) { request in
            capture.append(contentsOf: decoder.decode(request))
        }
        let port = UInt16.random(in: 49_152...60_000)
        let listeningPort = try await receiver.start(preferred: port)
        defer { receiver.stop() }

        let body = Data(#"{"schema":"magpie.gateway-event.v1","id":"event-42","type":"request.error","time":"2026-12-11T10:15:00Z","conversation":"conversation-hash","project":"demo-project","error":{"message":"Selected model is at capacity","detailsAvailable":true},"reason":"response_failed"}"#.utf8)
        let accepted = try await send(body: body, port: listeningPort, token: token, agent: "magpie")
        XCTAssertEqual(accepted.statusCode, 204)

        let events = capture.snapshot
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(event.sessionID, "magpie:conversation-hash")
        XCTAssertEqual(event.cwd, "demo-project")
        XCTAssertEqual(event.dedupeKey, "magpie:8:event-42")
        guard case .errorObserved(let message, nil) = event.kind else {
            return XCTFail("Expected Magpie request.error to become a pet error event")
        }
        XCTAssertEqual(message, "Magpie 接口请求失败：Selected model is at capacity")

        let badToken = try await send(body: body, port: listeningPort, token: "wrong", agent: "magpie")
        XCTAssertEqual(badToken.statusCode, 403)
        let browserOrigin = try await send(body: body, port: listeningPort, token: token, agent: "magpie",
                                           origin: "https://example.test")
        XCTAssertEqual(browserOrigin.statusCode, 403)
        XCTAssertEqual(capture.snapshot.count, 1, "Rejected requests must not reach the event decoder")
    }

    private func send(body: Data, port: UInt16, token: String, agent: String,
                      origin: String? = nil) async throws -> HTTPURLResponse {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/event")!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "X-Pet-Token")
        request.setValue(agent, forHTTPHeaderField: "X-Pet-Agent")
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        let (_, response) = try await URLSession.shared.data(for: request)
        return try XCTUnwrap(response as? HTTPURLResponse)
    }
}

/// Tests control listener state delivery, including callbacks queued after
/// cancellation, while the production lifecycle still runs on its serial queue.
private final class ReceiverLifecycleFixture {
    let queue: DispatchQueue
    let listeners: [ControlledReceiverListener]
    let factory: ControlledReceiverListenerFactory
    let receiver: EventReceiver

    init(listenerCount: Int) {
        let queue = DispatchQueue(label: "PetCoreTests.receiver-lifecycle")
        self.queue = queue
        let listeners = (0..<listenerCount).map { ControlledReceiverListener(index: $0) }
        self.listeners = listeners
        let factory = ControlledReceiverListenerFactory(listeners: listeners)
        self.factory = factory
        receiver = EventReceiver(token: "isolated-test-token", queue: queue,
                                 listenerFactory: { try factory.make(port: $0) }, onRequest: { _ in })
    }

    func start(preferred: UInt16 = 55_000, attempts: UInt16 = 10) -> ReceiverStartOperation {
        let capture = ReceiverStartCapture()
        let receiver = receiver
        let task = Task {
            do {
                capture.finish(.port(try await receiver.start(preferred: preferred, attempts: attempts)))
            } catch is CancellationError {
                capture.finish(.cancelled)
            } catch let EventReceiver.ReceiverError.portsBusy(low, high) {
                capture.finish(.portsBusy(low, high))
            } catch {
                capture.finish(.failure(String(describing: error)))
            }
        }
        return ReceiverStartOperation(task: task, capture: capture)
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }
}

private struct ReceiverStartOperation {
    let task: Task<Void, Never>
    let capture: ReceiverStartCapture
}

private final class ReceiverStartCapture: @unchecked Sendable {
    enum Outcome: Equatable {
        case port(UInt16), cancelled, portsBusy(UInt16, UInt16), failure(String)
    }

    let completed = XCTestExpectation(description: "receiver start completes")
    private let lock = NSLock()
    private var result: Outcome?

    var outcome: Outcome? {
        lock.lock(); defer { lock.unlock() }
        return result
    }

    func finish(_ outcome: Outcome) {
        lock.lock(); result = outcome; lock.unlock()
        completed.fulfill()
    }
}

private final class ControlledReceiverListenerFactory: @unchecked Sendable {
    private enum FactoryError: Error { case unexpectedAttempt }
    private let lock = NSLock()
    private let listeners: [ControlledReceiverListener]
    private var ports: [UInt16] = []

    init(listeners: [ControlledReceiverListener]) { self.listeners = listeners }

    var attemptedPorts: [UInt16] {
        lock.lock(); defer { lock.unlock() }
        return ports
    }

    func make(port: UInt16) throws -> EventReceiver.Listener {
        lock.lock(); defer { lock.unlock() }
        let index = ports.count
        ports.append(port)
        guard index < listeners.count else { throw FactoryError.unexpectedAttempt }
        return listeners[index].listener
    }
}

private final class ControlledReceiverListener: @unchecked Sendable {
    let started: XCTestExpectation
    private let lock = NSLock()
    private var onState: (@Sendable (EventReceiver.ListenerState) -> Void)?
    private var cancellations = 0

    init(index: Int) {
        started = XCTestExpectation(description: "listener \(index) starts")
    }

    var cancelCount: Int {
        lock.lock(); defer { lock.unlock() }
        return cancellations
    }

    var listener: EventReceiver.Listener {
        EventReceiver.Listener(start: { [self] onState, _, _ in
            lock.lock(); self.onState = onState; lock.unlock()
            started.fulfill()
        }, cancel: { [self] in
            lock.lock(); cancellations += 1; lock.unlock()
        })
    }

    func emit(_ state: EventReceiver.ListenerState) {
        lock.lock(); let callback = onState; lock.unlock()
        callback?(state)
    }
}

private final class DecodedEventCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [PetEvent] = []

    func append(contentsOf newEvents: [PetEvent]) {
        lock.lock()
        events.append(contentsOf: newEvents)
        lock.unlock()
    }

    var snapshot: [PetEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}
