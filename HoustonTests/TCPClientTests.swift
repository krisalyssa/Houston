import XCTest
import Darwin
@testable import Houston

final class TCPClientTests: XCTestCase {

    // MARK: - Port validation

    func testConnectFailsSynchronouslyForPortOutsideValidRange() {
        for port in [-1, 0, 65536, Int.max] {
            let client = TCPClient(host: "127.0.0.1", port: port)
            let delegate = RecordingTCPClientDelegate()
            client.delegate = delegate
            client.connect()

            XCTAssertEqual(delegate.faults.count, 1,
                           "expected one failure for port \(port)")
            guard let fault = delegate.faults.first as? TCPClientError else {
                XCTFail("expected TCPClientError for port \(port), got \(String(describing: delegate.faults.first))")
                continue
            }
            guard case .invalidPort = fault else {
                XCTFail("expected .invalidPort for port \(port), got \(fault)")
                continue
            }
            XCTAssertEqual(delegate.connectCount, 0)
            XCTAssertEqual(delegate.disconnectCount, 0)
        }
    }

    func testInvalidPortErrorDescriptionIsActionable() {
        XCTAssertEqual(TCPClientError.invalidPort.errorDescription,
                       "Invalid port number. Enter a value between 1 and 65535.")
    }

    // MARK: - Lifecycle against a local server

    func testClientReceivesPayloadThenDisconnectsWhenServerCloses() throws {
        let payload = Data("1.5, 2.5\n3.5".utf8)
        let server = try TCPServerFixture(payload: payload)
        server.start()
        defer { server.stop() }

        let delegate = runClientAgainst(server: server)

        XCTAssertTrue(delegate.faults.isEmpty,
                      "unexpected failure: \(delegate.faults)")
        XCTAssertEqual(delegate.connectCount, 1)
        XCTAssertEqual(delegate.disconnectCount, 1)
        XCTAssertEqual(delegate.receivedData.joined(),
                       String(decoding: payload, as: UTF8.self))
    }

    func testClientDisconnectsWithoutDataWhenServerClosesImmediately() throws {
        let server = try TCPServerFixture(payload: Data())
        server.start()
        defer { server.stop() }

        let delegate = runClientAgainst(server: server)

        XCTAssertTrue(delegate.faults.isEmpty,
                      "unexpected failure: \(delegate.faults)")
        XCTAssertEqual(delegate.connectCount, 1)
        XCTAssertEqual(delegate.disconnectCount, 1)
        XCTAssertTrue(delegate.receivedData.isEmpty)
    }

    // MARK: - Helpers

    /// Connects a client to the fixture server and waits for the client to
    /// reach a terminal state (disconnect or failure).
    private func runClientAgainst(server: TCPServerFixture,
                                  file: StaticString = #filePath,
                                  line: UInt = #line) -> RecordingTCPClientDelegate {
        let client = TCPClient(host: "127.0.0.1", port: Int(server.port))
        let delegate = RecordingTCPClientDelegate()
        client.delegate = delegate

        let terminal = expectation(description: "client reached terminal state")
        delegate.onTerminal = { terminal.fulfill() }

        client.connect()
        waitForExpectations(timeout: 10.0)

        client.disconnect()
        return delegate
    }
}

/// Records everything a TCPClient sends to its delegate. Thread-safe:
/// client callbacks arrive on a background queue.
private final class RecordingTCPClientDelegate: TCPClientDelegate {
    private let lock = NSLock()
    private var _connectCount = 0
    private var _received: [String] = []
    private var _disconnectCount = 0
    private var _faults: [Error] = []

    /// Called after disconnect or failure; at most once per client run.
    var onTerminal: (() -> Void)?

    var connectCount: Int { lock.withLock { _connectCount } }
    var receivedData: [String] { lock.withLock { _received } }
    var disconnectCount: Int { lock.withLock { _disconnectCount } }
    var faults: [Error] { lock.withLock { _faults } }

    func tcpClientDidConnect(_ client: TCPClient) {
        lock.lock()
        _connectCount += 1
        lock.unlock()
    }

    func tcpClient(_ client: TCPClient, didReceiveData data: String) {
        lock.lock()
        _received.append(data)
        lock.unlock()
    }

    func tcpClientDidDisconnect(_ client: TCPClient) {
        lock.lock()
        _disconnectCount += 1
        lock.unlock()
        onTerminal?()
    }

    func tcpClient(_ client: TCPClient, didFailWithError error: Error) {
        lock.lock()
        _faults.append(error)
        lock.unlock()
        onTerminal?()
    }
}

/// Minimal single-connection TCP server for tests: binds an ephemeral port on
/// loopback, accepts exactly one client, writes `payload`, then closes.
private final class TCPServerFixture {
    enum FixtureError: Error {
        case socket
        case bind(posixError: Int32)
        case listen(posixError: Int32)
        case getsockname(posixError: Int32)
    }

    let payload: Data
    private let listenFD: Int32
    private(set) var port: UInt16
    private let acceptQueue = DispatchQueue(label: "tests.houston.tcp-server-fixture")

    init(payload: Data) throws {
        self.payload = payload

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FixtureError.socket }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse,
                   socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0 // Kernel assigns an ephemeral port.
        // INADDR_LOOPBACK is a host-order constant; sin_addr.s_addr expects
        // network byte order, so convert explicitly.
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian

        let bindResult = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            throw FixtureError.bind(posixError: errno)
        }

        guard listen(fd, 1) == 0 else {
            close(fd)
            throw FixtureError.listen(posixError: errno)
        }

        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddress) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard nameResult == 0 else {
            close(fd)
            throw FixtureError.getsockname(posixError: errno)
        }

        port = UInt16(bigEndian: boundAddress.sin_port)
        listenFD = fd
    }

    func start() {
        acceptQueue.async { [self] in
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            if !payload.isEmpty {
                sendAll(payload, to: clientFD)
            }
            close(clientFD)
        }
    }

    func stop() {
        close(listenFD)
    }

    private func sendAll(_ data: Data, to socketFD: Int32) {
        var remaining = data.count
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            while remaining > 0 {
                let sent = send(socketFD, bytes + (data.count - remaining), remaining, 0)
                if sent <= 0 { break }
                remaining -= sent
            }
        }
    }
}
