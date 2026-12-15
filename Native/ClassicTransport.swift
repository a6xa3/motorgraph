import CryptoKit
import Foundation
import IOBluetooth

/// Only paired, explicitly selected Serial Port Profile devices are eligible.
/// The cached channel is for listing only. Re-query SDP before each connection.
struct ClassicScanner {
    let address: String
    let name: String
    let channel: BluetoothRFCOMMChannelID

    init?(address: String, name: String?, paired: Bool, major: UInt32, services: UInt32,
          serialPorts: [BluetoothRFCOMMChannelID]) {
        guard paired, let address = ClassicTransport.canonicalAddress(address),
              major != kBluetoothDeviceClassMajorAudio, major != kBluetoothDeviceClassMajorPhone,
              services & UInt32(kBluetoothServiceClassMajorAudio | kBluetoothServiceClassMajorTelephony) == 0,
              serialPorts.count == 1, let channel = serialPorts.first, (1...30).contains(channel) else { return nil }
        self.address = address
        let label = name?.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespaces) ?? ""
        self.name = label.isEmpty ? "Bluetooth SPP" : label
        self.channel = channel
    }

    init?(_ device: IOBluetoothDevice) {
        let list = BluetoothSDPServiceAttributeID(kBluetoothSDPAttributeIdentifierServiceClassIDList.rawValue)
        let spp = IOBluetoothSDPUUID(uuid16: BluetoothSDPUUID16(kBluetoothSDPUUID16ServiceClassSerialPort.rawValue))
        var ports: [BluetoothRFCOMMChannelID] = []
        for case let record as IOBluetoothSDPServiceRecord in device.services ?? [] {
            // A UUID elsewhere in the record (e.g. a profile descriptor) does not identify the service.
            guard let classes = record.getAttributeDataElement(list)?.getArrayValue() as? [IOBluetoothSDPDataElement],
                  classes.first?.getUUIDValue()?.isEqual(to: spp) == true else { continue }
            var channel: BluetoothRFCOMMChannelID = 0
            guard record.getRFCOMMChannelID(&channel) == kIOReturnSuccess else { return nil }
            ports.append(channel)
        }
        self.init(address: device.addressString ?? "", name: device.name, paired: device.isPaired(),
                  major: device.deviceClassMajor, services: device.serviceClassMajor, serialPorts: ports)
    }
}

enum ClassicEvent {
    case opened(String)
    case written(Int)
    case data(Data, HostInstant)
    case failed(Error)
}

@MainActor
protocol ClassicPort: AnyObject {
    var onEvent: ((ClassicEvent) -> Void)? { get set }
    func open(address: String) throws
    func write(_ data: Data, token: Int) throws
    func close()
}

@MainActor
private final class RFCOMMPort: NSObject, ClassicPort, IOBluetoothRFCOMMChannelDelegate {
    var onEvent: ((ClassicEvent) -> Void)?
    private var device: IOBluetoothDevice?
    private var scanner: ClassicScanner?
    private var channel: IOBluetoothRFCOMMChannel?

    static var paired: [(IOBluetoothDevice, ClassicScanner)] {
        (IOBluetoothDevice.pairedDevices() ?? []).compactMap {
            guard let device = $0 as? IOBluetoothDevice, let scanner = ClassicScanner(device) else { return nil }
            return (device, scanner)
        }
    }

    func open(address: String) throws {
        let matches = Self.paired.filter { $0.1.address == address }
        guard matches.count == 1, let (selected, cached) = matches.first else {
            throw OBDIssue("Сканер не найден среди сопряжённых устройств с одним портом SPP. Проверьте Bluetooth в настройках macOS.")
        }
        device = selected
        scanner = cached
        guard selected.performSDPQuery(self) == kIOReturnSuccess else {
            throw OBDIssue("Не удалось запросить сервисы Bluetooth Classic.")
        }
    }

    @objc nonisolated func sdpQueryComplete(_ sender: IOBluetoothDevice!, status: IOReturn) {
        guard let sender else { return }
        let id = ObjectIdentifier(sender)
        DispatchQueue.main.async {
            guard let device = self.device, id == ObjectIdentifier(device), self.channel == nil else { return }
            guard status == kIOReturnSuccess, let fresh = ClassicScanner(device),
                  fresh.address == self.scanner?.address else {
                self.onEvent?(.failed(OBDIssue("Сканер не подтвердил единственный последовательный порт SPP.")))
                return
            }
            self.scanner = fresh
            var opened: IOBluetoothRFCOMMChannel?
            let result = device.openRFCOMMChannelAsync(&opened, withChannelID: fresh.channel, delegate: self)
            guard result == kIOReturnSuccess, let opened, opened.delegate() as AnyObject? === self else {
                self.onEvent?(.failed(OBDIssue("Не удалось открыть канал Bluetooth Classic.")))
                return
            }
            self.channel = opened
        }
    }

    // IOBluetooth owns callback buffers. Copy immediately, then serialize all events on the main queue.
    nonisolated func rfcommChannelOpenComplete(_ sender: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        guard let sender else { return }
        let id = ObjectIdentifier(sender)
        DispatchQueue.main.async {
            guard let channel = self.channel, ObjectIdentifier(channel) == id, let scanner = self.scanner else { return }
            guard status == kIOReturnSuccess, channel.isOpen(), !channel.isIncoming(),
                  channel.getID() == scanner.channel, channel.getDevice() === self.device else {
                self.onEvent?(.failed(OBDIssue("Сканер не подтвердил подключение по SPP.")))
                return
            }
            self.onEvent?(.opened(scanner.name))
        }
    }

    nonisolated func rfcommChannelData(_ sender: IOBluetoothRFCOMMChannel!, data: UnsafeMutableRawPointer!, length: Int) {
        let stamp = HostInstant.now()
        guard let sender, let data, length > 0 else { return }
        deliver(sender, .data(Data(bytes: data, count: length), stamp))
    }

    nonisolated func rfcommChannelWriteComplete(_ sender: IOBluetoothRFCOMMChannel!,
                                               refcon: UnsafeMutableRawPointer!, status: IOReturn) {
        guard let sender else { return }
        deliver(sender, status == kIOReturnSuccess ? .written(Int(bitPattern: refcon))
                : .failed(OBDIssue("Ошибка отправки команды через Bluetooth Classic.")))
    }

    nonisolated func rfcommChannelClosed(_ sender: IOBluetoothRFCOMMChannel!) {
        if let sender { deliver(sender, .failed(OBDIssue("Сканер Bluetooth Classic отключился."))) }
    }

    private nonisolated func deliver(_ sender: IOBluetoothRFCOMMChannel, _ event: ClassicEvent) {
        let id = ObjectIdentifier(sender)
        DispatchQueue.main.async {
            guard let channel = self.channel, ObjectIdentifier(channel) == id else { return }
            self.onEvent?(event)
        }
    }

    func write(_ data: Data, token: Int) throws {
        guard let channel, channel.isOpen(), channel.delegate() as AnyObject? === self,
              data.count <= channel.getMTU() else { throw OBDIssue("Канал SPP не готов к отправке команды.") }
        var bytes = data
        let result = bytes.withUnsafeMutableBytes { buffer in
            channel.writeAsync(buffer.baseAddress, length: UInt16(buffer.count), refcon: UnsafeMutableRawPointer(bitPattern: token))
        }
        guard result == kIOReturnSuccess else { throw OBDIssue("Сканер не принял команду по SPP.") }
    }

    func close() {
        if let channel, channel.delegate() as AnyObject? === self {
            _ = channel.setDelegate(nil)
            _ = channel.close()
        }
        channel = nil
        device = nil
        scanner = nil
    }
}

@MainActor
final class ClassicTransport: NSObject, OBDTransport {
    var onExchange: ((String, String, String?, OBDExchangeTime) -> Void)?
    var gate = CommandGate()
    private(set) var deviceIdentifier: UUID?
    private(set) var scannerInfo: ScannerInfo?
    private let address: String
    private let port: any ClassicPort
    private let replyTimeout: Duration
    private var lease: AdapterLease?
    private var deadline: Task<Void, Never>?
    private var connecting: CheckedContinuation<Void, Error>?
    private var pending: (command: String, reply: ELMReply, waiter: CheckedContinuation<String, Error>)?
    private var sequence = 0
    private var terminalError: Error?

    convenience init(address: String) {
        self.init(address: address, port: RFCOMMPort(), replyTimeout: .seconds(5))
    }

    init(address: String, port: any ClassicPort, replyTimeout: Duration) {
        self.address = address
        self.port = port
        self.replyTimeout = replyTimeout
    }

    static func pairedScanners() -> [ScannerChoice] {
        RFCOMMPort.paired.map { .classic(address: $0.1.address, name: $0.1.name) }
    }

    nonisolated static func canonicalAddress(_ value: String) -> String? {
        let parts = value.split(separator: value.contains("-") ? "-" : ":", omittingEmptySubsequences: false)
        guard parts.count == 6, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isHexDigit } })
        else { return nil }
        let address = parts.joined(separator: ":").uppercased()
        return ["00:00:00:00:00:00", "FF:FF:FF:FF:FF:FF"].contains(address) ? nil : address
    }

    func connect() async throws {
        try Task.checkCancellation()
        guard deviceIdentifier == nil, terminalError == nil, let address = Self.canonicalAddress(address) else {
            throw OBDIssue("Выберите сканер Bluetooth Classic заново.")
        }
        // Namespace the lock and metadata key without putting the hardware address in the recording.
        let hash = SHA256.hash(data: Data("bluetooth_spp:\(address)".utf8))
        var bytes = Array(hash.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let id = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        lease = try AdapterLease(identifier: id)
        deviceIdentifier = id
        port.onEvent = { [weak self] in self?.handle($0) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                connecting = waiter
                startTimer(.seconds(20), "Таймаут подключения по Bluetooth Classic.")
                do {
                    try Task.checkCancellation()
                    try port.open(address: address)
                } catch { terminate(error) }
            }
        } onCancel: { Task { @MainActor in self.close() } }
        if Task.isCancelled { close(); throw CancellationError() }
    }

    func ask(_ command: String) async throws -> String {
        try Task.checkCancellation()
        try gate.check(command)
        if let terminalError { throw terminalError }
        guard scannerInfo != nil, pending == nil else { throw OBDIssue("Канал SPP занят или отключён.") }
        sequence += 1
        let token = sequence
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                pending = (command, ELMReply(sent: .now()), waiter)
                startTimer(replyTimeout, "Таймаут команды \(command). Соединение закрыто.")
                do {
                    try Task.checkCancellation()
                    try port.write(Data((command + "\r").utf8), token: token)
                } catch { terminate(error) }
            }
        } onCancel: { Task { @MainActor in if self.sequence == token { self.close() } } }
    }

    private func handle(_ event: ClassicEvent) {
        guard terminalError == nil else { return }
        switch event {
        case .opened(let name):
            guard let waiter = connecting else { return }
            scannerInfo = ScannerInfo(name: name, transport: "bluetooth_spp", service: "1101")
            deadline?.cancel()
            connecting = nil
            waiter.resume()
            return
        case .written(let token):
            guard token == sequence else { return }
            pending?.reply.acknowledge()
        case .data(let data, let stamp):
            guard pending != nil else {
                if !data.allSatisfy({ [9, 10, 13, 32].contains($0) }) {
                    terminate(OBDIssue("Сканер ответил вне ожидаемой команды."))
                }
                return
            }
            do { try pending?.reply.append(data, at: stamp) }
            catch { terminate(error); return }
        case .failed(let error): terminate(error); return
        }
        guard let current = pending, let response = current.reply.response else { return }
        deadline?.cancel()
        pending = nil
        onExchange?(current.command, response, nil, current.reply.timing(finished: .now()))
        current.waiter.resume(returning: response)
    }

    private func startTimer(_ duration: Duration, _ message: String) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard !Task.isCancelled else { return }
            self?.terminate(OBDIssue(message))
        }
    }

    func close() { terminate(CancellationError()) }

    private func terminate(_ error: Error) {
        guard terminalError == nil else { return }
        terminalError = error
        deadline?.cancel()
        port.onEvent = nil
        port.close()
        lease = nil
        connecting?.resume(throwing: error)
        connecting = nil
        if let current = pending {
            pending = nil
            let raw = String(decoding: current.reply.bytes, as: UTF8.self)
            onExchange?(current.command, raw, error.localizedDescription, current.reply.timing(finished: .now()))
            current.waiter.resume(throwing: error)
        }
    }
}
