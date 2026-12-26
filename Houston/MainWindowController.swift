import Cocoa

/// Main window: connection controls on top, line chart above a scrolling
/// table of received values.
final class MainWindowController: NSWindowController {

    // MARK: - UI elements

    private let tableView = NSTableView()
    private let chartView = LineChartView()
    private let hostTextField = NSTextField(string: "127.0.0.1")
    private let portTextField = NSTextField(string: "9000")
    private let connectButton = NSButton()
    private let disconnectButton = NSButton()
    private let clearButton = NSButton()

    // MARK: - State

    private var tcpClient: TCPClient?
    private var dataBuffer: [Double] = []
    private static let maxDataPoints = 1000

    // MARK: - Init

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = "Houston"
        window.minSize = NSSize(width: 520, height: 400)
        window.center()
        self.init(window: window)
        buildUI()
        updateButtonStates()
    }

    // MARK: - UI construction

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        let hostLabel = NSTextField(labelWithString: "Host:")
        let portLabel = NSTextField(labelWithString: "Port:")
        hostTextField.widthAnchor.constraint(equalToConstant: 180).isActive = true
        portTextField.widthAnchor.constraint(equalToConstant: 70).isActive = true

        configureButton(connectButton, title: "Connect", action: #selector(connectButtonClicked(_:)))
        configureButton(disconnectButton, title: "Disconnect", action: #selector(disconnectButtonClicked(_:)))
        configureButton(clearButton, title: "Clear", action: #selector(clearButtonClicked(_:)))

        let controlBar = NSStackView(views: [hostLabel, hostTextField, portLabel,
                                             portTextField, connectButton,
                                             disconnectButton, clearButton])
        controlBar.orientation = .horizontal
        controlBar.spacing = 8
        controlBar.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        controlBar.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let valueColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Value"))
        valueColumn.title = "Value"
        valueColumn.width = 120
        valueColumn.resizingMask = .autoresizingMask
        tableView.addTableColumn(valueColumn)
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.dataSource = self
        tableView.delegate = self

        let tableScroll = NSScrollView()
        tableScroll.documentView = tableView
        tableScroll.hasVerticalScroller = true
        tableScroll.translatesAutoresizingMaskIntoConstraints = false

        chartView.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(controlBar)
        contentView.addSubview(separator)
        contentView.addSubview(chartView)
        contentView.addSubview(tableScroll)

        NSLayoutConstraint.activate([
            controlBar.topAnchor.constraint(equalTo: contentView.topAnchor),
            controlBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            controlBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            separator.topAnchor.constraint(equalTo: controlBar.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            chartView.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 1),
            chartView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            chartView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            chartView.bottomAnchor.constraint(equalTo: contentView.centerYAnchor, constant: -1),

            tableScroll.topAnchor.constraint(equalTo: contentView.centerYAnchor, constant: 1),
            tableScroll.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            tableScroll.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            tableScroll.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    private func configureButton(_ button: NSButton, title: String, action: Selector) {
        button.title = title
        button.bezelStyle = .rounded
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func updateButtonStates() {
        connectButton.isEnabled = tcpClient == nil
        disconnectButton.isEnabled = tcpClient != nil
        clearButton.isEnabled = !dataBuffer.isEmpty
    }

    // MARK: - Actions

    @objc private func connectButtonClicked(_ sender: NSButton) {
        guard let host = hostTextField.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            showAlert("Missing Host", "Enter a host name or IP address.")
            return
        }
        guard let portText = portTextField.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              let port = Int(portText), (1...65535).contains(port) else {
            showAlert("Invalid Port", "Enter a port number between 1 and 65535.")
            return
        }

        let client = TCPClient(host: host, port: port)
        client.delegate = self
        tcpClient = client
        client.connect()
        updateButtonStates()
    }

    @objc private func disconnectButtonClicked(_ sender: NSButton) {
        tcpClient?.disconnect()
        tcpClient = nil
        updateButtonStates()
    }

    @objc private func clearButtonClicked(_ sender: NSButton) {
        dataBuffer.removeAll()
        tableView.reloadData()
        chartView.updateData([])
        updateButtonStates()
    }

    private func showAlert(_ message: String, _ info: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        alert.alertStyle = .warning
        alert.runModal()
    }

    private func scrollToLatestRow() {
        let lastRow = tableView.numberOfRows - 1
        if lastRow >= 0 {
            tableView.scrollRowToVisible(lastRow)
        }
    }
}

// MARK: - Table data source / delegate

extension MainWindowController: NSTableViewDataSource, NSTableViewDelegate {

    func numberOfRows(in tableView: NSTableView) -> Int {
        dataBuffer.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("DataCell")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = id
            let textField = NSTextField(labelWithString: "")
            textField.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(textField)
            cell.textField = textField
            NSLayoutConstraint.activate([
                textField.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                textField.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
                textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        cell.textField?.stringValue = String(format: "%.2f", dataBuffer[row])
        return cell
    }
}

// MARK: - TCPClientDelegate

extension MainWindowController: TCPClientDelegate {

    func tcpClientDidConnect(_ client: TCPClient) {
        DispatchQueue.main.async {
            self.showAlert("Connected", "Connected to \(client.host):\(client.port).")
        }
    }

    func tcpClient(_ client: TCPClient, didReceiveData data: String) {
        DispatchQueue.main.async {
            let separators = CharacterSet(charactersIn: ",\n\r\t;")
            for token in data.components(separatedBy: separators) {
                let trimmed = token.trimmingCharacters(in: .whitespaces)
                if let value = Double(trimmed) {
                    self.dataBuffer.append(value)
                    if self.dataBuffer.count > MainWindowController.maxDataPoints {
                        self.dataBuffer.removeFirst(self.dataBuffer.count - MainWindowController.maxDataPoints)
                    }
                }
            }
            self.tableView.reloadData()
            self.chartView.updateData(self.dataBuffer)
            self.scrollToLatestRow()
            self.updateButtonStates()
        }
    }

    func tcpClientDidDisconnect(_ client: TCPClient) {
        DispatchQueue.main.async {
            self.tcpClient = nil
            self.updateButtonStates()
            self.showAlert("Disconnected", "The connection to \(client.host):\(client.port) was closed.")
        }
    }

    func tcpClient(_ client: TCPClient, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.tcpClient = nil
            self.updateButtonStates()
            self.showAlert("Connection Failed", error.localizedDescription)
        }
    }
}