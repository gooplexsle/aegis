import Foundation
import Network

/// 一次 hook 投递。
public struct HookRequest: Sendable {
    public var headers: [String: String]
    public var body: Data
    public var receivedAt: Date
}

/// 本机 HTTP 接收端：只绑 127.0.0.1，只收 `POST /event`，校验 token 后立刻 204 并断开。
/// 解析只做最小子集（请求行 + 头 + Content-Length），不支持 chunked / keep-alive。
public final class EventReceiver: @unchecked Sendable {
    public enum ReceiverError: Error, CustomStringConvertible {
        case portsBusy(UInt16, UInt16)
        public var description: String {
            switch self {
            case .portsBusy(let low, let high): return "端口 \(low)…\(high) 都被占用"
            }
        }
    }

    static let maxBody = 4 << 20
    static let maxHeader = 16 << 10
    static let maxConnections = 64

    /// A small internal seam lets lifecycle tests deliver listener states in a
    /// controlled order without binding the installed application's port.
    enum ListenerState: Sendable { case ready, unavailable, cancelled }

    struct Listener: Sendable {
        let start: @Sendable (@escaping @Sendable (ListenerState) -> Void,
                              @escaping @Sendable (NWConnection) -> Void, DispatchQueue) -> Void
        let cancel: @Sendable () -> Void
    }

    typealias ListenerFactory = @Sendable (UInt16) throws -> Listener

    private struct Binding {
        let id: UUID
        let startID: UUID
        let port: UInt16
        let listener: Listener
    }

    private final class PendingStart {
        let id: UUID
        let preferred: UInt16
        let attempts: UInt16
        let cancellation: StartCancellation
        let continuation: CheckedContinuation<UInt16, Error>
        var offset: UInt16 = 0

        init(id: UUID, preferred: UInt16, attempts: UInt16, cancellation: StartCancellation,
             continuation: CheckedContinuation<UInt16, Error>) {
            self.id = id
            self.preferred = preferred
            self.attempts = attempts
            self.cancellation = cancellation
            self.continuation = continuation
        }
    }

    /// Cancellation can happen before the start block reaches the receiver
    /// queue. Remember it synchronously so that block cannot start a listener.
    private final class StartCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock(); cancelled = true; lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
    }

    private let queue: DispatchQueue
    private let token: Data
    private let onRequest: @Sendable (HookRequest) -> Void
    private let listenerFactory: ListenerFactory
    // Binding, pendingStart and connections are only accessed on queue.
    private var binding: Binding?
    private var pendingStart: PendingStart?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let metricsLock = NSLock()
    private var boundPort: UInt16 = 0
    private var rejectionCount = 0

    public var port: UInt16 {
        metricsLock.lock(); defer { metricsLock.unlock() }
        return boundPort
    }

    /// 被拒的请求数（token 不对 / 格式错），debug 用。
    public var rejected: Int {
        metricsLock.lock(); defer { metricsLock.unlock() }
        return rejectionCount
    }

    public convenience init(token: String, onRequest: @escaping @Sendable (HookRequest) -> Void) {
        self.init(token: token, listenerFactory: { try Self.makeNetworkListener($0) }, onRequest: onRequest)
    }

    init(token: String, queue: DispatchQueue = DispatchQueue(label: "ClaudePet.receiver"),
         listenerFactory: @escaping ListenerFactory,
         onRequest: @escaping @Sendable (HookRequest) -> Void) {
        self.queue = queue
        self.token = Data(token.utf8)
        self.listenerFactory = listenerFactory
        self.onRequest = onRequest
    }

    /// 从 `preferred` 起尝试 `attempts` 个端口，返回实际绑定的端口。
    /// A new start replaces the previous run. Stopping or cancelling a pending
    /// start completes it with CancellationError, including during port fallback.
    public func start(preferred: UInt16, attempts: UInt16 = 10) async throws -> UInt16 {
        let id = UUID()
        let cancellation = StartCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !cancellation.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    stopOnQueue()
                    pendingStart = PendingStart(id: id, preferred: preferred, attempts: attempts,
                                                cancellation: cancellation, continuation: continuation)
                    bindNext()
                }
            }
            try Task.checkCancellation()
            return port
        } onCancel: {
            cancellation.cancel()
            queue.async { [self] in
                guard pendingStart?.id == id || binding?.startID == id else { return }
                stopOnQueue()
            }
        }
    }

    /// Serializes shutdown with binding and callbacks. A start still in progress
    /// is resumed with CancellationError; a later explicit start can run again.
    public func stop() {
        queue.async { [self] in stopOnQueue() }
    }

    private func stopOnQueue() {
        let previousBinding = binding
        let previousStart = pendingStart
        let previousConnections = Array(connections.values)
        binding = nil
        pendingStart = nil
        connections.removeAll()
        setPort(0)
        previousBinding?.listener.cancel()
        previousConnections.forEach { $0.cancel() }
        previousStart?.continuation.resume(throwing: CancellationError())
    }

    private func bindNext() {
        guard let start = pendingStart else { return }
        guard !start.cancellation.isCancelled else { stopOnQueue(); return }
        guard start.offset < start.attempts else {
            pendingStart = nil
            start.continuation.resume(throwing: ReceiverError.portsBusy(
                start.preferred, start.preferred &+ start.attempts &- 1))
            return
        }
        let candidate = start.preferred &+ start.offset
        start.offset += 1
        do {
            let listener = try listenerFactory(candidate)
            let id = UUID()
            binding = Binding(id: id, startID: start.id, port: candidate, listener: listener)
            listener.start({ [weak self] state in
                guard let self else { return }
                self.queue.async { [weak self] in self?.handle(state, bindingID: id) }
            }, { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.queue.async { [weak self] in
                    guard let self, self.binding?.id == id, self.pendingStart == nil else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection)
                }
            }, queue)
        } catch {
            pendingStart = nil
            start.continuation.resume(throwing: error)
        }
    }

    private func handle(_ state: ListenerState, bindingID: UUID) {
        // Cancelled candidates can still deliver queued ready/failure callbacks.
        guard let current = binding, current.id == bindingID else { return }
        switch state {
        case .ready:
            guard let start = pendingStart else { return }
            guard !start.cancellation.isCancelled else { stopOnQueue(); return }
            pendingStart = nil
            setPort(current.port)
            start.continuation.resume(returning: current.port)
        case .unavailable:
            binding = nil
            setPort(0)
            current.listener.cancel()
            bindNext()
        case .cancelled:
            binding = nil
            setPort(0)
            let start = pendingStart
            pendingStart = nil
            start?.continuation.resume(throwing: CancellationError())
        }
    }

    private static func makeNetworkListener(_ value: UInt16) throws -> Listener {
        guard let nwPort = NWEndpoint.Port(rawValue: value) else {
            throw ReceiverError.portsBusy(value, value)
        }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        params.allowLocalEndpointReuse = false
        params.acceptLocalOnly = true
        let listener = try NWListener(using: params)
        return Listener(start: { onState, onConnection, queue in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: onState(.ready)
                case .failed, .waiting: onState(.unavailable)
                case .cancelled: onState(.cancelled)
                default: break
                }
            }
            listener.newConnectionHandler = onConnection
            listener.start(queue: queue)
        }, cancel: { listener.cancel() })
    }

    private func setPort(_ value: UInt16) {
        metricsLock.lock(); boundPort = value; metricsLock.unlock()
    }

    private func reject(_ connection: NWConnection, status: String) {
        metricsLock.lock(); rejectionCount += 1; metricsLock.unlock()
        respond(connection, status: status)
    }

    // MARK: - 连接

    private func accept(_ connection: NWConnection) {
        guard connections.count < Self.maxConnections else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.connections[id] = nil
            default: break
            }
        }
        connection.start(queue: queue)
        // 2s 内收不完就断。
        queue.asyncAfter(deadline: .now() + 2) { [weak connection] in connection?.cancel() }
        read(connection, parser: RequestParser())
    }

    private func read(_ connection: NWConnection, parser: RequestParser) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] chunk, _, complete, error in
            guard let self, self.connections[ObjectIdentifier(connection)] != nil else { return }
            switch parser.append(chunk ?? Data()) {
            case .incomplete where error == nil && !complete:
                self.read(connection, parser: parser)
            case .incomplete, .bad:
                self.reject(connection, status: "400 Bad Request")
            case .tooLarge:
                self.reject(connection, status: "413 Payload Too Large")
            case .done(let headers, let body):
                guard self.authorized(headers) else {
                    self.reject(connection, status: "403 Forbidden")
                    return
                }
                self.respond(connection, status: "204 No Content")
                self.onRequest(HookRequest(headers: headers, body: body, receivedAt: Date()))
            }
        }
    }

    private func authorized(_ headers: [String: String]) -> Bool {
        // 浏览器发起的请求一定带 Origin：直接拒（防网页往 localhost 打）。
        if headers["origin"] != nil { return false }
        guard headers["x-pet-agent"].map({ $0 == "codex" }) ?? true else { return false }
        guard let given = headers["x-pet-token"] else { return false }
        return Self.constantTimeEqual(Data(given.utf8), token)
    }

    private func respond(_ connection: NWConnection, status: String) {
        let text = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(text.utf8), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: - 解析（纯函数，便于测试）

    enum Parsed: Equatable {
        case incomplete, bad, tooLarge
        case done([String: String], Data)
    }

    static func parse(_ buffer: Data) -> Parsed {
        RequestParser(buffer: buffer).result()
    }

    /// Stateful per-connection parser. Network callbacks run on the receiver's
    /// serial queue, so the accumulated buffer and header state have one owner.
    /// Header delimiter search resumes at the only bytes that could overlap the
    /// next delimiter; once parsed, body chunks never rescan or rebuild headers.
    final class RequestParser: @unchecked Sendable {
        private static let separator = Data("\r\n\r\n".utf8)

        private var buffer: Data
        private var nextHeaderSearchOffset = 0
        private var headers: [String: String]?
        private var bodyOffset: Int?
        private var contentLength: Int?

        init(buffer: Data = Data()) {
            self.buffer = buffer
        }

        func append(_ chunk: Data) -> Parsed {
            if !chunk.isEmpty { buffer.append(chunk) }
            return result()
        }

        func result() -> Parsed {
            if headers == nil {
                let searchStart = buffer.index(buffer.startIndex, offsetBy: nextHeaderSearchOffset)
                guard let range = buffer.range(of: Self.separator, in: searchStart..<buffer.endIndex) else {
                    let possibleSeparatorBytes = Self.incompleteSeparatorSuffixLength(in: buffer)
                    guard buffer.count - possibleSeparatorBytes <= EventReceiver.maxHeader else {
                        return .tooLarge
                    }
                    nextHeaderSearchOffset = max(0, buffer.count - (Self.separator.count - 1))
                    return .incomplete
                }

                switch Self.parseHeader(buffer, separatorRange: range) {
                case .bad:
                    return .bad
                case .tooLarge:
                    return .tooLarge
                case .parsed(let parsedHeaders, let parsedBodyOffset, let parsedContentLength):
                    headers = parsedHeaders
                    bodyOffset = parsedBodyOffset
                    contentLength = parsedContentLength
                }
            }

            guard let headers, let bodyOffset, let contentLength else { return .bad }
            guard buffer.count - bodyOffset >= contentLength else { return .incomplete }
            let start = buffer.index(buffer.startIndex, offsetBy: bodyOffset)
            let end = buffer.index(start, offsetBy: contentLength)
            return .done(headers, Data(buffer[start..<end]))
        }

        private enum HeaderResult {
            case bad, tooLarge
            case parsed(headers: [String: String], bodyOffset: Int, contentLength: Int)
        }

        private static func parseHeader(_ buffer: Data,
                                        separatorRange: Range<Data.Index>) -> HeaderResult {
            guard separatorRange.lowerBound - buffer.startIndex <= EventReceiver.maxHeader else { return .bad }
            guard let head = String(data: buffer[buffer.startIndex..<separatorRange.lowerBound],
                                    encoding: .utf8) else { return .bad }
            let lines = head.components(separatedBy: "\r\n")
            let requestLine = lines.first?.split(separator: " ") ?? []
            guard requestLine.count == 3, requestLine[0] == "POST", requestLine[1] == "/event" else {
                return .bad
            }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            if headers["transfer-encoding"] != nil { return .bad }
            guard let length = headers["content-length"].flatMap(Int.init), length >= 0 else { return .bad }
            guard length <= EventReceiver.maxBody else { return .tooLarge }
            return .parsed(headers: headers,
                           bodyOffset: separatorRange.upperBound - buffer.startIndex,
                           contentLength: length)
        }

        private static func incompleteSeparatorSuffixLength(in buffer: Data) -> Int {
            guard !buffer.isEmpty else { return 0 }
            for length in stride(from: Self.separator.count - 1, through: 1, by: -1) {
                guard buffer.count >= length else { continue }
                if buffer.suffix(length) == Self.separator.prefix(length) {
                    return length
                }
            }
            return 0
        }
    }

    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { diff |= a ^ b }
        return diff == 0
    }
}
