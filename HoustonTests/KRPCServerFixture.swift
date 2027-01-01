import Foundation
import Darwin
@testable import Houston

// Shared fixture server for kRPC connection tests. The handler runs on the
// fixture's accept queue; the connection closes when the handler returns, so
// a handler that needs the socket to stay open (to keep the fixture's
// close-after-handler from racing the client's terminal state) should block
// on a semaphore until the test signals.

final class KRPCServerFixture {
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

final class ServerConnection {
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

func krpcHandshakeResponse(status: Krpc_Schema_ConnectionResponse.Status = .ok,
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

func krpcResponse(id: UInt64,
                  results: [Krpc_Schema_ProcedureResult],
                  error: Krpc_Schema_Error? = nil) -> Data {
    var response = Krpc_Schema_Response()
    response.id = id
    response.results = results
    if let error = error {
        response.error = error
    }
    var envelope = Krpc_Schema_Message()
    envelope.content = .response(response)
    return try! envelope.serializedData()
}

func krpcStreamUpdate(_ results: [Krpc_Schema_StreamResult]) -> Data {
    var update = Krpc_Schema_StreamUpdate()
    update.results = results
    var envelope = Krpc_Schema_Message()
    envelope.content = .streamUpdate(update)
    return try! envelope.serializedData()
}

func krpcDisconnect(reason: Krpc_Schema_Disconnect.Reason = .closed,
                    message: String = "") -> Data {
    var disconnect = Krpc_Schema_Disconnect()
    disconnect.reason = reason
    disconnect.message = message
    var envelope = Krpc_Schema_Message()
    envelope.content = .disconnect(disconnect)
    return try! envelope.serializedData()
}