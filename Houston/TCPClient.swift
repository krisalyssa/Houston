import Foundation
import Network

extension String {
    /// Returns `nil` when the string is empty, otherwise the string itself.
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

/// Errors surfaced by TCPClient.
enum TCPClientError: LocalizedError {
    case invalidPort

    var errorDescription: String? {
        switch self {
        case .invalidPort:
            return "Invalid port number. Enter a value between 1 and 65535."
        }
    }
}

/// Delegate notified of TCP connection lifecycle events.
///
/// Callbacks may arrive on a background queue; consumers should hop to the
/// main thread before touching UI.
protocol TCPClientDelegate: AnyObject {
    func tcpClientDidConnect(_ client: TCPClient)
    func tcpClient(_ client: TCPClient, didReceiveData data: Data)
    func tcpClientDidDisconnect(_ client: TCPClient)
    func tcpClient(_ client: TCPClient, didFailWithError error: Error)
}

/// A small binary TCP client built on Network.framework.
///
/// Connect to a host/port, then continuously receive data. Each received
/// chunk is handed to the delegate as raw `Data`; framing and parsing are
/// left to the consumer (see `KRPCConnection`). Data can be sent back with
/// `send(_:)`.
final class TCPClient {
    /// Remote host (IP address or DNS name).
    let host: String
    /// Remote port.
    let port: Int

    weak var delegate: TCPClientDelegate?

    private var connection: NWConnection?
    private var hasFinished = false

    init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    // MARK: - Connecting

    func connect() {
        guard let rawPort = UInt16(exactly: port), rawPort > 0,
              let nwPort = NWEndpoint.Port(rawValue: rawPort) else {
            delegate?.tcpClient(self, didFailWithError: TCPClientError.invalidPort)
            return
        }

        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        self.connection = connection

        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.delegate?.tcpClientDidConnect(self)
                self.receiveNext()
            case .failed(let error):
                self.finish(withError: error)
            case .cancelled:
                self.finish(withError: nil)
            default:
                break
            }
        }

        connection.start(queue: DispatchQueue.global(qos: .userInitiated))
    }

    /// Stop the connection. No further delegate callbacks follow a local
    /// disconnect.
    func disconnect() {
        hasFinished = true
        connection?.cancel()
    }

    // MARK: - Receiving

    private func receiveNext() {
        guard let connection = connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.hasFinished else { return }

            if let error = error {
                self.finish(withError: error)
                return
            }

            if let data = data, !data.isEmpty {
                self.delegate?.tcpClient(self, didReceiveData: data)
            }

            if isComplete {
                self.finish(withError: nil)
                return
            }

            self.receiveNext()
        }
    }

    // MARK: - Sending

    /// Send raw bytes to the server. Send failures are reported to the
    /// delegate through `tcpClient(_:didFailWithError:)`.
    func send(_ data: Data) {
        guard let connection = connection, !hasFinished else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self = self, !self.hasFinished else { return }
            if let error = error {
                self.finish(withError: error)
            }
        })
    }

    /// Terminal state: cancel the connection exactly once and notify the
    /// delegate either with an error or as a clean disconnect.
    private func finish(withError error: Error?) {
        guard !hasFinished else { return }
        hasFinished = true
        connection?.cancel()

        if let error = error {
            delegate?.tcpClient(self, didFailWithError: error)
        } else {
            delegate?.tcpClientDidDisconnect(self)
        }
    }
}