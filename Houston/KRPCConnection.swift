import Foundation

/// Errors raised by the kRPC connection layer.
enum KRPCConnectionError: LocalizedError {
    /// The server rejected the handshake with a non-OK status.
    case handshakeRejected(status: Krpc_Schema_ConnectionResponse.Status, message: String)
    /// The server speaks a protocol version Houston does not support.
    case protocolVersionMismatch(requested: UInt32, received: UInt32)
    /// A frame could not be parsed as a `krpc.schema.Message`.
    case malformedMessage
    /// An operation that requires an established connection was attempted
    /// before the handshake completed.
    case notEstablished

    var errorDescription: String? {
        switch self {
        case .handshakeRejected(let status, let message):
            if message.isEmpty {
                return "The kRPC server rejected the connection (status: \(status))."
            }
            return "The kRPC server rejected the connection: \(message)"
        case .protocolVersionMismatch(let requested, let received):
            return "The kRPC server speaks protocol version \(received); Houston requested \(requested)."
        case .malformedMessage:
            return "The kRPC server sent a message Houston could not parse."
        case .notEstablished:
            return "The kRPC connection is not established."
        }
    }
}

/// Delegate notified of kRPC connection lifecycle events.
///
/// Callbacks may arrive on a background queue; consumers should hop to the
/// main thread before touching UI.
protocol KRPCConnectionDelegate: AnyObject {
    /// The handshake succeeded and the connection is ready for calls.
    func krpcConnectionDidEstablish(_ connection: KRPCConnection,
                                    response: Krpc_Schema_ConnectionResponse)
    /// A response to a previously sent Request arrived, matched by id.
    func krpcConnection(_ connection: KRPCConnection,
                        didReceiveResponse id: UInt64,
                        results: [Krpc_Schema_ProcedureResult],
                        error: Krpc_Schema_Error?)
    /// A telemetry StreamUpdate arrived.
    func krpcConnection(_ connection: KRPCConnection, didReceiveStreamUpdate results: [Krpc_Schema_StreamResult])
    /// The server sent a Disconnect message before closing.
    func krpcConnection(_ connection: KRPCConnection, didReceiveServerDisconnect disconnect: Krpc_Schema_Disconnect)
    /// The TCP connection closed without a server Disconnect message.
    func krpcConnectionDidDisconnect(_ connection: KRPCConnection)
    /// The connection failed. This is terminal; no further callbacks follow.
    func krpcConnection(_ connection: KRPCConnection, didFailWithError error: Error)
}

/// A kRPC client connection: performs the version-3 handshake, sends
/// single-procedure Requests, and delivers Responses, StreamUpdates, and
/// Disconnect messages to its delegate.
///
/// Built on `TCPClient` (binary transport) and `KRPCFrameDecoder` (length-
/// prefixed framing). Values inside procedure results are codec-encoded;
/// this layer delivers raw protobufs and leaves decoding to callers via
/// `KRPCCodec`.
///
/// State is guarded by a lock so the public API may be called from any
/// thread; received frames are processed on the TCP callback queue and
/// delegate callbacks are delivered after the lock is released. A framing
/// or parse error is terminal: buffered bytes may be dropped, since the
/// stream can no longer be trusted to line up with frame boundaries.
final class KRPCConnection: TCPClientDelegate {

    /// The kRPC protocol version Houston speaks.
    static let protocolVersion: UInt32 = 3

    private enum State {
        case idle
        case connecting
        case awaitingHandshake
        case established
        case finished
    }

    /// What a received frame turned into, delivered once processing ends.
    private enum Event {
        case established(Krpc_Schema_ConnectionResponse)
        case response(id: UInt64, results: [Krpc_Schema_ProcedureResult], error: Krpc_Schema_Error?)
        case streamUpdate([Krpc_Schema_StreamResult])
        case serverDisconnect(Krpc_Schema_Disconnect)
        case failure(Error)
    }

    /// Remote host (IP address or DNS name).
    let host: String
    /// Remote port.
    let port: Int
    /// Name reported to the server in the handshake.
    let clientName: String

    weak var delegate: KRPCConnectionDelegate?

    private let client: TCPClient
    private let lock = NSLock()
    private var decoder = KRPCFrameDecoder()
    private var state: State = .idle
    private var nextRequestID: UInt64 = 1
    private var pendingRequestIDs = Set<UInt64>()

    init(host: String, port: Int, clientName: String = "Houston") {
        self.host = host
        self.port = port
        self.clientName = clientName
        self.client = TCPClient(host: host, port: port)
        self.client.delegate = self
    }

    // MARK: - Public API

    /// Start connecting. The handshake is sent automatically once the TCP
    /// connection is ready. Calling this more than once is a no-op.
    func connect() {
        lock.lock()
        guard state == .idle else {
            lock.unlock()
            return
        }
        state = .connecting
        lock.unlock()
        client.connect()
    }

    /// Close the connection. No delegate callbacks follow a local disconnect.
    /// To reconnect, create a new `KRPCConnection`.
    func disconnect() {
        lock.lock()
        state = .finished
        lock.unlock()
        client.disconnect()
    }

    /// Send a single-procedure Request. Returns the request id, or `nil` if
    /// the connection is not established. The matching Response arrives
    /// through the delegate, identified by the returned id.
    @discardableResult
    func call(service: String, procedure: String, arguments: [Krpc_Schema_Argument] = []) -> UInt64? {
        lock.lock()
        guard state == .established else {
            lock.unlock()
            return nil
        }
        let id = nextRequestID
        nextRequestID += 1
        pendingRequestIDs.insert(id)
        lock.unlock()

        var procedureCall = Krpc_Schema_ProcedureCall()
        procedureCall.service = service
        procedureCall.procedure = procedure
        procedureCall.arguments = arguments

        var request = Krpc_Schema_Request()
        request.id = id
        request.calls = [procedureCall]

        var message = Krpc_Schema_Message()
        message.content = .request(request)
        send(message)
        return id
    }

    // MARK: - TCPClientDelegate

    func tcpClientDidConnect(_ client: TCPClient) {
        lock.lock()
        guard state == .connecting else {
            lock.unlock()
            return
        }
        state = .awaitingHandshake
        lock.unlock()

        var connectionRequest = Krpc_Schema_ConnectionRequest()
        connectionRequest.clientName = clientName
        connectionRequest.protocolVersion = Self.protocolVersion

        var message = Krpc_Schema_Message()
        message.content = .connectionRequest(connectionRequest)
        send(message)
    }

    func tcpClient(_ client: TCPClient, didReceiveData data: Data) {
        var events: [Event] = []

        lock.lock()
        do {
            let frames = try decoder.append(data)
            for frame in frames {
                if let event = try handle(frame) {
                    events.append(event)
                }
            }
        } catch {
            events.append(.failure(error))
        }
        lock.unlock()

        for event in events {
            deliver(event)
        }
    }

    func tcpClientDidDisconnect(_ client: TCPClient) {
        lock.lock()
        guard state != .finished else {
            lock.unlock()
            return
        }
        state = .finished
        lock.unlock()
        delegate?.krpcConnectionDidDisconnect(self)
    }

    func tcpClient(_ client: TCPClient, didFailWithError error: Error) {
        fail(with: error)
    }

    // MARK: - Internals

    /// Serialize and send one message as a length-prefixed frame.
    private func send(_ message: Krpc_Schema_Message) {
        do {
            client.send(KRPCFraming.encodeFrame(try message.serializedData()))
        } catch {
            fail(with: error)
        }
    }

    /// Interpret one complete frame. Called with `lock` held; mutates state
    /// directly and never delivers or re-locks.
    private func handle(_ frame: Data) throws -> Event? {
        var message = Krpc_Schema_Message()
        do {
            try message.merge(serializedData: frame)
        } catch {
            throw KRPCConnectionError.malformedMessage
        }

        switch message.content {
        case .connectionResponse(let response):
            guard state == .awaitingHandshake else { return nil }
            guard response.status == .ok else {
                return .failure(KRPCConnectionError.handshakeRejected(status: response.status,
                                                                      message: response.message))
            }
            guard response.protocolVersion == Self.protocolVersion else {
                return .failure(KRPCConnectionError.protocolVersionMismatch(requested: Self.protocolVersion,
                                                                            received: response.protocolVersion))
            }
            state = .established
            return .established(response)

        case .response(let response):
            // Drop responses whose id was never requested (stale or unsolicited).
            guard pendingRequestIDs.contains(response.id) else { return nil }
            pendingRequestIDs.remove(response.id)
            return .response(id: response.id,
                             results: response.results,
                             error: response.hasError ? response.error : nil)

        case .streamUpdate(let update):
            return .streamUpdate(update.results)

        case .disconnect(let disconnect):
            state = .finished
            return .serverDisconnect(disconnect)

        case .request, .connectionRequest, .none:
            return nil
        }
    }

    /// Deliver a processed event to the delegate. Called without `lock` held.
    private func deliver(_ event: Event) {
        switch event {
        case .established(let response):
            delegate?.krpcConnectionDidEstablish(self, response: response)
        case .response(let id, let results, let error):
            delegate?.krpcConnection(self, didReceiveResponse: id, results: results, error: error)
        case .streamUpdate(let results):
            delegate?.krpcConnection(self, didReceiveStreamUpdate: results)
        case .serverDisconnect(let disconnect):
            delegate?.krpcConnection(self, didReceiveServerDisconnect: disconnect)
            client.disconnect()
        case .failure(let error):
            fail(with: error)
        }
    }

    /// Transition to the terminal failed state exactly once, close the TCP
    /// connection, and notify the delegate.
    private func fail(with error: Error) {
        lock.lock()
        guard state != .finished else {
            lock.unlock()
            return
        }
        state = .finished
        lock.unlock()
        client.disconnect()
        delegate?.krpcConnection(self, didFailWithError: error)
    }
}