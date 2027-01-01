import Foundation

/// Handles kRPC connection and streaming, extracting the logic from the UI
/// so it can be unit-tested. Owns the DataBuffer and the connection state.
///
/// v1 hardcodes a single stream: `SpaceCenter.get_Funds` (a double). The
/// handshake response triggers the AddStream call; the returned stream id
/// filters StreamResults, whose values are decoded and appended to the
/// buffer. All callbacks are delivered on the main queue.
///
/// Delegate callbacks arrive on the TCP callback queue while `connect` /
/// `disconnect` and the UI read state on the main thread, so the connection
/// and stream state are guarded by a lock. The data buffer is only touched
/// on the main queue and needs no guard.
final class KRPCStreamController: KRPCConnectionDelegate {

    // MARK: - Types

    enum StreamError: LocalizedError {
        case addStreamFailed(String)
        case streamResultError(String)

        var errorDescription: String? {
            switch self {
            case .addStreamFailed(let message):
                return "Failed to add stream: \(message)"
            case .streamResultError(let message):
                return "Stream error: \(message)"
            }
        }
    }

    // MARK: - State

    /// Main-queue only: mutated in `onDataUpdated` dispatches and read by
    /// the table/chart, never from the TCP callback queue.
    private(set) var dataBuffer = DataBuffer()

    /// Guards the connection and stream state below.
    private let lock = NSLock()
    private var _connection: KRPCConnection?
    private var _streamID: UInt64?
    private var _addStreamRequestID: UInt64?
    private var _alertedErrors: Set<String> = []

    /// The current connection, or nil once disconnected or failed.
    var connection: KRPCConnection? {
        lock.lock()
        defer { lock.unlock() }
        return _connection
    }

    // MARK: - Callbacks

    /// Called when the connection is established and AddStream is sent.
    var onConnected: (() -> Void)?

    /// Called when new data arrives and the buffer should be reloaded.
    var onDataUpdated: (() -> Void)?

    /// Called when the connection disconnects (server or error).
    var onDisconnected: ((String?) -> Void)?

    /// Called when an error occurs (alert-worthy).
    var onError: ((String) -> Void)?

    // MARK: - Connection

    func connect(host: String, port: Int) {
        lock.lock()
        guard _connection == nil else {
            lock.unlock()
            return
        }
        let conn = KRPCConnection(host: host, port: port)
        conn.delegate = self
        _connection = conn
        lock.unlock()
        conn.connect()
    }

    func disconnect() {
        lock.lock()
        let conn = _connection
        _connection = nil
        _streamID = nil
        _addStreamRequestID = nil
        _alertedErrors.removeAll()
        lock.unlock()
        conn?.disconnect()
    }

    func clear() {
        dataBuffer.removeAll()
    }

    // MARK: - KRPCConnectionDelegate

    func krpcConnectionDidEstablish(_ connection: KRPCConnection,
                                    response: Krpc_Schema_ConnectionResponse) {
        // Send AddStream to subscribe to SpaceCenter.get_Funds.
        sendAddStream(on: connection)

        DispatchQueue.main.async { [weak self] in
            self?.onConnected?()
        }
    }

    func krpcConnection(_ connection: KRPCConnection,
                        didReceiveResponse id: UInt64,
                        results: [Krpc_Schema_ProcedureResult],
                        error: Krpc_Schema_Error?) {
        lock.lock()
        let isAddStream = id == _addStreamRequestID
        lock.unlock()
        guard isAddStream else { return }

        if let error = error {
            failAddStream(connection, message: errorMessage(error))
            return
        }

        guard let firstResult = results.first else {
            failAddStream(connection, message: "the response contained no results")
            return
        }

        if firstResult.hasError {
            failAddStream(connection, message: errorMessage(firstResult.error))
            return
        }

        if firstResult.isNull {
            failAddStream(connection, message: "AddStream returned a null stream ID")
            return
        }

        // Decode the stream ID (uint64).
        do {
            let value = try KRPCCodec.decode(firstResult.value, type: Self.uint64Type)
            guard case .uint64(let streamID) = value else {
                failAddStream(connection, message: "AddStream returned a non-uint64 value")
                return
            }
            lock.lock()
            _streamID = streamID
            _addStreamRequestID = nil
            lock.unlock()
        } catch {
            failAddStream(connection,
                          message: "failed to decode the stream ID: \(error.localizedDescription)")
        }
    }

    func krpcConnection(_ connection: KRPCConnection,
                        didReceiveStreamUpdate results: [Krpc_Schema_StreamResult]) {
        lock.lock()
        let streamID = _streamID
        lock.unlock()
        guard let streamID = streamID else { return }

        for streamResult in results {
            // Ignore results for any other stream; skip missing results.
            guard streamResult.id == streamID, streamResult.hasResult else { continue }

            let result = streamResult.result

            // Skip null results.
            if result.isNull {
                continue
            }

            // Surface each distinct error once.
            if result.hasError {
                let message = errorMessage(result.error)
                lock.lock()
                let isNew = !_alertedErrors.contains(message)
                _alertedErrors.insert(message)
                lock.unlock()
                if isNew {
                    DispatchQueue.main.async { [weak self] in
                        self?.onError?(StreamError.streamResultError(message).errorDescription
                                       ?? "Stream error")
                    }
                }
                continue
            }

            // Decode the value (v1 expects .double for SpaceCenter.get_Funds).
            do {
                let value = try KRPCCodec.decode(result.value, type: Self.doubleType)
                guard case .double(let doubleValue) = value else {
                    // Skip non-double types for v1.
                    continue
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.dataBuffer.append(value: doubleValue)
                    self.onDataUpdated?()
                }
            } catch {
                // Skip decode errors for v1.
                continue
            }
        }
    }

    func krpcConnection(_ connection: KRPCConnection,
                        didReceiveServerDisconnect disconnect: Krpc_Schema_Disconnect) {
        // KRPCConnection closes the TCP connection itself after this callback.
        let reason = Self.reasonDescription(disconnect.reason)
        let message = disconnect.message.isEmpty ? reason : "\(reason): \(disconnect.message)"

        resetState()
        DispatchQueue.main.async { [weak self] in
            self?.onDisconnected?(message)
        }
    }

    func krpcConnectionDidDisconnect(_ connection: KRPCConnection) {
        resetState()
        DispatchQueue.main.async { [weak self] in
            self?.onDisconnected?("The connection closed unexpectedly.")
        }
    }

    func krpcConnection(_ connection: KRPCConnection, didFailWithError error: Error) {
        resetState()
        DispatchQueue.main.async { [weak self] in
            self?.onDisconnected?(error.localizedDescription)
        }
    }

    // MARK: - Private

    /// Drop all connection and stream state. Called from terminal delegate
    /// callbacks on the TCP callback queue.
    private func resetState() {
        lock.lock()
        _connection = nil
        _streamID = nil
        _addStreamRequestID = nil
        _alertedErrors.removeAll()
        lock.unlock()
    }

    private func sendAddStream(on connection: KRPCConnection) {
        // Build the ProcedureCall for SpaceCenter.get_Funds. Per the
        // krpc.proto comment, a PROCEDURE_CALL value is the serialized
        // message itself — no length prefix, and KRPCCodec does not encode
        // this type.
        var call = Krpc_Schema_ProcedureCall()
        call.service = "SpaceCenter"
        call.procedure = "get_Funds"

        guard let serializedCall = try? call.serializedData() else {
            failAddStream(connection, message: "failed to serialize the AddStream call")
            return
        }

        var argument = Krpc_Schema_Argument()
        argument.position = 0
        argument.value = serializedCall

        let requestID = connection.call(
            service: "KRPC",
            procedure: "AddStream",
            arguments: [argument]
        )
        lock.lock()
        _addStreamRequestID = requestID
        lock.unlock()
    }

    /// Tear down after a failed AddStream: close the connection locally (no
    /// delegate callbacks follow), clear stream state, and alert on main.
    private func failAddStream(_ connection: KRPCConnection, message: String) {
        lock.lock()
        _addStreamRequestID = nil
        _streamID = nil
        _connection = nil
        lock.unlock()
        connection.disconnect()
        DispatchQueue.main.async { [weak self] in
            self?.onError?(StreamError.addStreamFailed(message).errorDescription
                           ?? "AddStream failed")
        }
    }

    private func errorMessage(_ error: Krpc_Schema_Error) -> String {
        if !error.description_p.isEmpty { return error.description_p }
        if !error.exception.isEmpty { return error.exception }
        return "an unknown error"
    }

    private static let uint64Type: Krpc_Schema_Type = {
        var type = Krpc_Schema_Type()
        type.code = .uint64
        return type
    }()

    private static let doubleType: Krpc_Schema_Type = {
        var type = Krpc_Schema_Type()
        type.code = .double
        return type
    }()

    private static func reasonDescription(_ reason: Krpc_Schema_Disconnect.Reason) -> String {
        switch reason {
        case .closed: return "The server closed the connection"
        case .serverStopped: return "The kRPC server stopped"
        case .removed: return "The server removed the stream"
        case .malformedMessage: return "The server received a malformed message"
        case .protocolError: return "The server hit a protocol error"
        case .timeout: return "The connection timed out"
        case .UNRECOGNIZED: return "The server disconnected"
        }
    }
}