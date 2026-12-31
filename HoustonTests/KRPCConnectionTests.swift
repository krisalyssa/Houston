import XCTest
import Darwin
@testable import Houston

final class KRPCConnectionTests: XCTestCase {

    func testCallBeforeConnectReturnsNil() {
        let connection = KRPCConnection(host: "127.0.0.1", port: 9)
        XCTAssertNil(connection.call(service: "KRPC", procedure: "GetServices"))
    }

    // MARK: - Handshake

    func testHandshakeEstablishesConnection() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let established = expectation(description: "connection established")
        let delegate = RecordingKRPCConnectionDelegate()
        delegate.onEstablished = { established.fulfill() }

        server.start { connection in
            let frame = try connection.readFrame()
            var handshake = Krpc_Schema_Message()
            try handshake.merge(serializedData: frame)
            guard case .connectionRequest(let request) = handshake.content else {
                XCTFail("expected connection request")
                return
            }
            XCTAssertEqual(request.clientName, "Houston")
            XCTAssertEqual(request.protocolVersion, KRPCConnection.protocolVersion)
            try connection.sendFrame(krpcHandshakeResponse())
        }

        let connection = KRPCConnection(host: "127.0.0.1", port: Int(server.port))
        connection.delegate = delegate
        connection.connect()
        waitForExpectations(timeout: 10.0)

        XCTAssertEqual(delegate.establishedResponses.count, 1)
        XCTAssertEqual(delegate.establishedResponses.first?.status, .ok)
        XCTAssertEqual(delegate.establishedResponses.first?.protocolVersion,
                       KRPCConnection.protocolVersion)
        XCTAssertTrue(delegate.failures.isEmpty)
        connection.disconnect()
    }

    func testHandshakeRejectedStatusFailsConnection() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let failed = expectation(description: "connection failed")
        let delegate = RecordingKRPCConnectionDelegate()
        delegate.onFailure = { failed.fulfill() }

        server.start { connection in
            _ = try connection.readFrame()
            try connection.sendFrame(krpcHandshakeResponse(
                status: .denied,
                message: "Server is full",
                protocolVersion: KRPCConnection.protocolVersion))
        }

        let connection = KRPCConnection(host: "127.0.0.1", port: Int(server.port))
        connection.delegate = delegate
        connection.connect()
        waitForExpectations(timeout: 10.0)

        XCTAssertEqual(delegate.establishedResponses.count, 0)
        XCTAssertEqual(delegate.failures.count, 1)
        guard case .handshakeRejected(let status, let message) =
                delegate.failures.first as? KRPCConnectionError else {
            XCTFail("expected handshakeRejected, got \(String(describing: delegate.failures.first))")
            return
        }
        XCTAssertEqual(status, .denied)
        XCTAssertEqual(message, "Server is full")
        connection.disconnect()
    }

    func testProtocolVersionMismatchFailsConnection() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let failed = expectation(description: "connection failed")
        let delegate = RecordingKRPCConnectionDelegate()
        delegate.onFailure = { failed.fulfill() }

        server.start { connection in
            _ = try connection.readFrame()
            try connection.sendFrame(krpcHandshakeResponse(
                status: .ok,
                message: "",
                protocolVersion: KRPCConnection.protocolVersion + 1))
        }

        let connection = KRPCConnection(host: "127.0.0.1", port: Int(server.port))
        connection.delegate = delegate
        connection.connect()
        waitForExpectations(timeout: 10.0)

        XCTAssertEqual(delegate.establishedResponses.count, 0)
        guard case .protocolVersionMismatch(let requested, let received) =
                delegate.failures.first as? KRPCConnectionError else {
            XCTFail("expected protocolVersionMismatch, got \(String(describing: delegate.failures.first))")
            return
        }
        XCTAssertEqual(requested, KRPCConnection.protocolVersion)
        XCTAssertEqual(received, KRPCConnection.protocolVersion + 1)
        connection.disconnect()
    }

    // MARK: - Calls

    func testCallReturnsNilBeforeEstablishedAndIdMatchesResponse() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let handshakeReceived = DispatchSemaphore(value: 0)
        let allowHandshakeResponse = DispatchSemaphore(value: 0)
        let established = DispatchSemaphore(value: 0)
        let holdOpen = DispatchSemaphore(value: 0)
        let responseDelivered = expectation(description: "response delivered")
        let delegate = RecordingKRPCConnectionDelegate()
        delegate.onEstablished = { established.signal() }
        delegate.onResponse = { responseDelivered.fulfill() }

        server.start { connection in
            let handshakeFrame = try connection.readFrame()
            var handshake = Krpc_Schema_Message()
            try handshake.merge(serializedData: handshakeFrame)
            guard case .connectionRequest(let request) = handshake.content else {
                XCTFail("expected connection request")
                return
            }
            XCTAssertEqual(request.protocolVersion, KRPCConnection.protocolVersion)
            handshakeReceived.signal()
            defer { allowHandshakeResponse.signal() }
            allowHandshakeResponse.wait()
            try connection.sendFrame(krpcHandshakeResponse())

            let requestFrame = try connection.readFrame()
            var requestMessage = Krpc_Schema_Message()
            try requestMessage.merge(serializedData: requestFrame)
            guard case .request(let request) = requestMessage.content else {
                XCTFail("expected request")
                return
            }
            XCTAssertEqual(request.id, 1)
            XCTAssertEqual(request.calls.first?.service, "KRPC")
            XCTAssertEqual(request.calls.first?.procedure, "GetServices")
            XCTAssertEqual(request.calls.first?.arguments.first?.value, Data([0x0A]))

            var result = Krpc_Schema_ProcedureResult()
            result.value = Data([0x01, 0x02, 0x03])
            try connection.sendFrame(krpcResponse(id: 1, results: [result]))
            // Keep the connection open until the test has made its final call,
            // so the fixture's close-after-handler doesn't race the assertions.
            _ = holdOpen.wait(timeout: .now() + 20)
        }

        let connection = KRPCConnection(host: "127.0.0.1", port: Int(server.port))
        connection.delegate = delegate
        connection.connect()

        guard handshakeReceived.wait(timeout: .now() + 10) == .success else {
            XCTFail("timed out waiting for handshake request")
            return
        }
        var argument = Krpc_Schema_Argument()
        argument.position = 0
        argument.value = Data([0x0A])
        // Before the handshake completes, the call is rejected without
        // consuming a request id.
        XCTAssertNil(connection.call(service: "KRPC",
                                      procedure: "GetServices",
                                      arguments: [argument]))
        allowHandshakeResponse.signal()

        guard established.wait(timeout: .now() + 10) == .success else {
            XCTFail("timed out waiting for the connection to establish")
            return
        }
        // The connection is established; this is the Request the server reads.
        XCTAssertEqual(connection.call(service: "KRPC",
                                        procedure: "GetServices",
                                        arguments: [argument]), 1)

        waitForExpectations(timeout: 10.0)

        XCTAssertEqual(delegate.responses.count, 1)
        XCTAssertEqual(delegate.responses.first?.id, 1)
        XCTAssertNil(delegate.responses.first?.error)
        XCTAssertEqual(delegate.responses.first?.results.first?.value,
                       Data([0x01, 0x02, 0x03]))
        XCTAssertEqual(connection.call(service: "KRPC", procedure: "GetServices"), 2)
        holdOpen.signal()
        connection.disconnect()
    }

    func testUnsolicitedResponseIdIsDropped() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let disconnected = expectation(description: "connection disconnected")
        let delegate = RecordingKRPCConnectionDelegate()
        delegate.onDisconnect = { disconnected.fulfill() }

        server.start { connection in
            _ = try connection.readFrame()
            try connection.sendFrame(krpcHandshakeResponse())
            var result = Krpc_Schema_ProcedureResult()
            result.value = Data([0xFF])
            try connection.sendFrame(krpcResponse(id: 99, results: [result]))
        }

        let connection = KRPCConnection(host: "127.0.0.1", port: Int(server.port))
        connection.delegate = delegate
        connection.connect()
        waitForExpectations(timeout: 10.0)

        XCTAssertEqual(delegate.establishedResponses.count, 1)
        XCTAssertTrue(delegate.responses.isEmpty)
        XCTAssertTrue(delegate.failures.isEmpty)
        connection.disconnect()
    }

    // MARK: - Streams

    func testStreamUpdateIsDelivered() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let streamDelivered = expectation(description: "stream update delivered")
        let delegate = RecordingKRPCConnectionDelegate()
        delegate.onStreamUpdate = { streamDelivered.fulfill() }

        server.start { connection in
            _ = try connection.readFrame()
            try connection.sendFrame(krpcHandshakeResponse())

            var value = Krpc_Schema_ProcedureResult()
            value.value = Data([0xDE, 0xAD, 0xBE, 0xEF])
            var streamResult = Krpc_Schema_StreamResult()
            streamResult.id = 7
            streamResult.result = value
            try connection.sendFrame(krpcStreamUpdate([streamResult]))
        }

        let connection = KRPCConnection(host: "127.0.0.1", port: Int(server.port))
        connection.delegate = delegate
        connection.connect()
        waitForExpectations(timeout: 10.0)

        XCTAssertEqual(delegate.streamUpdates.count, 1)
        XCTAssertEqual(delegate.streamUpdates.first?.count, 1)
        XCTAssertEqual(delegate.streamUpdates.first?.first?.id, 7)
        XCTAssertEqual(delegate.streamUpdates.first?.first?.result.value,
                       Data([0xDE, 0xAD, 0xBE, 0xEF]))
        connection.disconnect()
    }

    // MARK: - Disconnect

    func testServerDisconnectMessageIsDelivered() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let serverDisconnect = expectation(description: "server disconnect delivered")
        let quiet = DispatchSemaphore(value: 0)
        let delegate = RecordingKRPCConnectionDelegate()
        delegate.onServerDisconnect = { serverDisconnect.fulfill() }

        server.start { connection in
            _ = try connection.readFrame()
            try connection.sendFrame(krpcHandshakeResponse())
            try connection.sendFrame(krpcDisconnect(
                reason: .serverStopped,
                message: "shutting down"))
        }

        let connection = KRPCConnection(host: "127.0.0.1", port: Int(server.port))
        connection.delegate = delegate
        connection.connect()
        waitForExpectations(timeout: 10.0)

        XCTAssertEqual(delegate.serverDisconnects.count, 1)
        XCTAssertEqual(delegate.serverDisconnects.first?.reason, .serverStopped)
        XCTAssertEqual(delegate.serverDisconnects.first?.message, "shutting down")

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { quiet.signal() }
        XCTAssertEqual(quiet.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(delegate.disconnectCount, 0)
        XCTAssertTrue(delegate.failures.isEmpty)
    }

    func testServerCloseWithoutDisconnectMessageDeliversDisconnect() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let disconnected = expectation(description: "connection disconnected")
        let delegate = RecordingKRPCConnectionDelegate()
        delegate.onDisconnect = { disconnected.fulfill() }

        server.start { connection in
            _ = try connection.readFrame()
            try connection.sendFrame(krpcHandshakeResponse())
        }

        let connection = KRPCConnection(host: "127.0.0.1", port: Int(server.port))
        connection.delegate = delegate
        connection.connect()
        waitForExpectations(timeout: 10.0)

        XCTAssertEqual(delegate.establishedResponses.count, 1)
        XCTAssertEqual(delegate.disconnectCount, 1)
        XCTAssertTrue(delegate.serverDisconnects.isEmpty)
        XCTAssertTrue(delegate.failures.isEmpty)
    }

    func testMalformedFrameFailsConnection() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let failed = expectation(description: "connection failed")
        let delegate = RecordingKRPCConnectionDelegate()
        delegate.onFailure = { failed.fulfill() }

        server.start { connection in
            _ = try connection.readFrame()
            try connection.sendFrame(krpcHandshakeResponse())
            // Field 1 (request), length-delimited, declared 5 bytes, no payload.
            try connection.sendFrame(Data([0x0A, 0x05]))
        }

        let connection = KRPCConnection(host: "127.0.0.1", port: Int(server.port))
        connection.delegate = delegate
        connection.connect()
        waitForExpectations(timeout: 10.0)

        guard case .malformedMessage = delegate.failures.first as? KRPCConnectionError else {
            XCTFail("expected malformedMessage, got \(String(describing: delegate.failures.first))")
            return
        }
        connection.disconnect()
    }
}

private final class RecordingKRPCConnectionDelegate: KRPCConnectionDelegate {
    private let lock = NSLock()
    private var _establishedResponses: [Krpc_Schema_ConnectionResponse] = []
    private var _responses: [(id: UInt64, results: [Krpc_Schema_ProcedureResult], error: Krpc_Schema_Error?)] = []
    private var _streamUpdates: [[Krpc_Schema_StreamResult]] = []
    private var _serverDisconnects: [Krpc_Schema_Disconnect] = []
    private var _disconnectCount = 0
    private var _failures: [Error] = []

    var onEstablished: (() -> Void)?
    var onResponse: (() -> Void)?
    var onStreamUpdate: (() -> Void)?
    var onServerDisconnect: (() -> Void)?
    var onDisconnect: (() -> Void)?
    var onFailure: (() -> Void)?

    var establishedResponses: [Krpc_Schema_ConnectionResponse] {
        lock.withLock { _establishedResponses }
    }
    var responses: [(id: UInt64, results: [Krpc_Schema_ProcedureResult], error: Krpc_Schema_Error?)] {
        lock.withLock { _responses }
    }
    var streamUpdates: [[Krpc_Schema_StreamResult]] {
        lock.withLock { _streamUpdates }
    }
    var serverDisconnects: [Krpc_Schema_Disconnect] {
        lock.withLock { _serverDisconnects }
    }
    var disconnectCount: Int {
        lock.withLock { _disconnectCount }
    }
    var failures: [Error] {
        lock.withLock { _failures }
    }

    func krpcConnectionDidEstablish(_ connection: KRPCConnection,
                                    response: Krpc_Schema_ConnectionResponse) {
        lock.lock()
        _establishedResponses.append(response)
        lock.unlock()
        onEstablished?()
    }

    func krpcConnection(_ connection: KRPCConnection,
                        didReceiveResponse id: UInt64,
                        results: [Krpc_Schema_ProcedureResult],
                        error: Krpc_Schema_Error?) {
        lock.lock()
        _responses.append((id: id, results: results, error: error))
        lock.unlock()
        onResponse?()
    }

    func krpcConnection(_ connection: KRPCConnection, didReceiveStreamUpdate results: [Krpc_Schema_StreamResult]) {
        lock.lock()
        _streamUpdates.append(results)
        lock.unlock()
        onStreamUpdate?()
    }

    func krpcConnection(_ connection: KRPCConnection, didReceiveServerDisconnect disconnect: Krpc_Schema_Disconnect) {
        lock.lock()
        _serverDisconnects.append(disconnect)
        lock.unlock()
        onServerDisconnect?()
    }

    func krpcConnectionDidDisconnect(_ connection: KRPCConnection) {
        lock.lock()
        _disconnectCount += 1
        lock.unlock()
        onDisconnect?()
    }

    func krpcConnection(_ connection: KRPCConnection, didFailWithError error: Error) {
        lock.lock()
        _failures.append(error)
        lock.unlock()
        onFailure?()
    }
}

private final class KRPCServerFixture {
    enum FixtureError: Error {
        case socket
        case bind(errno: Int32)
        case listen(errno: Int32)
        case getsockname(errno: Int32)
    }

    private let listenFD: Int32
    private(set) var port: UInt16
    private let acceptQueue = DispatchQueue(label: "tests.houston.krpc-server-fixture")

    init() throws {
        listenFD = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw FixtureError.socket }
        let fd = listenFD

        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        address.sin_port = 0
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { throw FixtureError.bind(errno: errno) }

        guard listen(listenFD, 1) == 0 else { throw FixtureError.listen(errno: errno) }

        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard nameResult == 0 else { throw FixtureError.getsockname(errno: errno) }
        port = UInt16(bigEndian: assigned.sin_port)
    }

    func start(_ handler: @escaping (ServerConnection) throws -> Void) {
        acceptQueue.async { [listenFD] in
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            let connection = ServerConnection(fd: clientFD)
            do {
                try handler(connection)
            } catch {
                // The handler failed mid-exchange; close regardless.
            }
            connection.close()
        }
    }

    func stop() {
        close(listenFD)
    }
}

private final class ServerConnection {
    enum ConnectionError: Error {
        case closed
        case io
    }

    private let fd: Int32
    private var decoder = KRPCFrameDecoder()
    private var pendingFrames: [Data] = []

    init(fd: Int32) {
        self.fd = fd
    }

    /// Blocks until the next complete framed message is available.
    func readFrame() throws -> Data {
        while pendingFrames.isEmpty {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let received = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recv(fd, base, raw.count, 0)
            }
            guard received > 0 else { throw ConnectionError.closed }
            let frames = try decoder.append(Data(buffer.prefix(received)))
            pendingFrames.append(contentsOf: frames)
        }
        return pendingFrames.removeFirst()
    }

    func sendFrame(_ payload: Data) throws {
        try sendAll(KRPCFraming.encodeFrame(payload))
    }

    func close() {
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }

    private func sendAll(_ data: Data) throws {
        var remaining = data.count
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw ConnectionError.io }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            while remaining > 0 {
                let sent = send(fd, bytes + (data.count - remaining), remaining, 0)
                guard sent > 0 else { throw ConnectionError.io }
                remaining -= sent
            }
        }
    }
}

private func krpcHandshakeResponse(status: Krpc_Schema_ConnectionResponse.Status = .ok,
                                   message: String = "",
                                   protocolVersion: UInt32 = KRPCConnection.protocolVersion) -> Data {
    var response = Krpc_Schema_ConnectionResponse()
    response.status = status
    response.message = message
    response.protocolVersion = protocolVersion
    var envelope = Krpc_Schema_Message()
    envelope.content = .connectionResponse(response)
    return try! envelope.serializedData()
}

private func krpcResponse(id: UInt64, results: [Krpc_Schema_ProcedureResult]) -> Data {
    var response = Krpc_Schema_Response()
    response.id = id
    response.results = results
    var envelope = Krpc_Schema_Message()
    envelope.content = .response(response)
    return try! envelope.serializedData()
}

private func krpcStreamUpdate(_ results: [Krpc_Schema_StreamResult]) -> Data {
    var update = Krpc_Schema_StreamUpdate()
    update.results = results
    var envelope = Krpc_Schema_Message()
    envelope.content = .streamUpdate(update)
    return try! envelope.serializedData()
}

private func krpcDisconnect(reason: Krpc_Schema_Disconnect.Reason = .closed,
                            message: String = "") -> Data {
    var disconnect = Krpc_Schema_Disconnect()
    disconnect.reason = reason
    disconnect.message = message
    var envelope = Krpc_Schema_Message()
    envelope.content = .disconnect(disconnect)
    return try! envelope.serializedData()
}
