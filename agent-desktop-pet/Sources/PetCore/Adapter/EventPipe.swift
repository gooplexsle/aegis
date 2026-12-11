import Foundation

/// Ordered event stream shared by the Codex hook receiver and state store.
public final class EventPipe: @unchecked Sendable {
    public let stream: AsyncStream<PetEvent>
    private let continuation: AsyncStream<PetEvent>.Continuation
    private let lock = NSLock()
    private var pending = 0

    public init() {
        var cont: AsyncStream<PetEvent>.Continuation!
        stream = AsyncStream(bufferingPolicy: .bufferingNewest(1024)) { cont = $0 }
        continuation = cont
    }

    public func send(_ event: PetEvent) {
        lock.lock(); pending += 1; lock.unlock()
        continuation.yield(event)
    }

    /// Called by the consumer after it takes an event.
    public func didConsume() {
        lock.lock(); pending = max(0, pending - 1); lock.unlock()
    }

    public var queueLength: Int {
        lock.lock(); defer { lock.unlock() }
        return pending
    }

    public func finish() { continuation.finish() }
}
