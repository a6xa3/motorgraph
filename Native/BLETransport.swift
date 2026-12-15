import CoreBluetooth
import Foundation

// The manager delivers all callbacks on the main queue, which also owns the continuations.
@MainActor
final class BLETransport: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    enum Purpose { case telemetry, scan, inspect, validate }
    var onExchange: ((String, String, String?, OBDExchangeTime) -> Void)?
    var gate = CommandGate()
    private(set) var deviceIdentifier: UUID?
    private(set) var inventory = ""
    private let requestedDevice: UUID?
    private let scanSeconds: Double
    private let purpose: Purpose
    private(set) var discovery = BLEDiscovery()
    private(set) var scannerInfo: ScannerInfo?
    private(set) var profileError: String?
    private var writeType = CBCharacteristicWriteType.withResponse
    private var inspectedServices: Set<ObjectIdentifier> = []

    init(device: UUID? = nil, scanSeconds: Double = 5, purpose: Purpose = .telemetry) {
        self.requestedDevice = device
        self.scanSeconds = scanSeconds
        self.purpose = purpose
        super.init()
    }

    private var serviceIDs: [CBUUID] {
        let ids = requestedDevice == nil && purpose == .telemetry ? [BLEProfile.brom.service] : Array(BLEProfile.services)
        return ids.map { CBUUID(string: $0) }
    }
    private enum Phase { case idle, waiting, scanning, opening, services, characteristics, subscribing, ready, ended }
    private var phase = Phase.idle
    private var manager: CBCentralManager?
    private var matches: [UUID: CBPeripheral] = [:]
    private var terminalError: Error?
    private var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var lock: AdapterLease?
    private var connectWaiter: CheckedContinuation<Void, Error>?
    private var deadline: Task<Void, Never>?

    private final class Exchange {
        let command: String
        let id: UUID
        let waiter: CheckedContinuation<String, Error>
        var reply: ELMReply
        var waitingToSend: Data?

        init(_ command: String, id: UUID, waiter: CheckedContinuation<String, Error>) {
            self.command = command
            self.id = id
            self.waiter = waiter
            self.reply = ELMReply(sent: .now())
        }
    }
    private var exchange: Exchange?

    func connect() async throws {
        try Task.checkCancellation()
        guard phase == .idle else { throw OBDIssue("Для нового подключения нужен новый сеанс Bluetooth.") }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else { waiter.resume(throwing: CancellationError()); return }
                connectWaiter = waiter
                phase = .waiting
                manager = CBCentralManager(delegate: self, queue: .main)
                startDeadline(15, message: "Истекло время ожидания доступности Bluetooth.")
            }
        } onCancel: {
            Task { @MainActor in
                if self.connectWaiter != nil { self.terminate(CancellationError()) }
            }
        }
        if Task.isCancelled { close(); throw CancellationError() }
    }

    func ask(_ command: String) async throws -> String {
        try Task.checkCancellation()
        try gate.check(command)
        guard purpose == .telemetry, phase == .ready, let peripheral, let tx else {
            throw terminalError ?? OBDIssue("Нет соединения со сканером.")
        }
        guard exchange == nil else { throw OBDIssue("Сканер ещё отвечает на предыдущую команду.") }
        let data = Data((command + "\r").utf8)
        guard data.count <= peripheral.maximumWriteValueLength(for: writeType) else {
            throw OBDIssue("Команда превышает размер записи BLE.")
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                guard !Task.isCancelled else { waiter.resume(throwing: CancellationError()); return }
                startDeadline(5, message: "Таймаут команды \(command). Соединение закрыто.")
                let pending = Exchange(command, id: id, waiter: waiter)
                exchange = pending
                if writeType == .withoutResponse {
                    pending.waitingToSend = data
                    sendWhenReady(peripheral)
                } else {
                    peripheral.writeValue(data, for: tx, type: .withResponse)
                }
            }
        } onCancel: {
            Task { @MainActor in
                if self.exchange?.id == id { self.terminate(CancellationError()) }
            }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse device: CBPeripheral) {
        sendWhenReady(device)
    }

    private func sendWhenReady(_ device: CBPeripheral) {
        guard device === peripheral, phase == .ready, let tx, let exchange,
              let data = exchange.waitingToSend, device.canSendWriteWithoutResponse else { return }
        exchange.waitingToSend = nil
        exchange.reply = ELMReply(sent: .now())
        exchange.reply.acknowledge() // No ATT write callback. Still wait for the full ELM prompt.
        device.writeValue(data, for: tx, type: .withoutResponse)
    }

    func close() { terminate(CancellationError()) }

    private func terminate(_ error: Error, at finished: HostInstant = .now()) {
        guard phase != .ended else { return }
        phase = .ended
        terminalError = error
        deadline?.cancel()
        deadline = nil
        if let manager {
            if manager.isScanning { manager.stopScan() }
            if let peripheral {
                peripheral.delegate = nil
                manager.cancelPeripheralConnection(peripheral)
            }
            manager.delegate = nil
        }
        lock = nil
        matches.removeAll()
        peripheral = nil
        tx = nil
        rx = nil
        manager = nil
        let waiting = connectWaiter
        connectWaiter = nil
        let pending = exchange
        exchange = nil
        if let pending {
            let raw = String(decoding: pending.reply.bytes, as: UTF8.self)
            onExchange?(pending.command, raw, error.localizedDescription, pending.reply.timing(finished: finished))
            pending.waiter.resume(throwing: error)
        }
        waiting?.resume(throwing: error)
    }

    private func startDeadline(_ seconds: Int, message: String) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.terminate(OBDIssue(message))
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard manager === central, phase != .ended else { return }
        switch central.state {
        case .poweredOn:
            if phase == .waiting {
                phase = .scanning
                includeConnected(central)
                central.scanForPeripherals(withServices: nil, options: nil)
                deadline?.cancel()
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(self?.scanSeconds ?? 5)) } catch { return }
                    guard !Task.isCancelled else { return }
                    self?.finishScan()
                }
            }
        case .unknown, .resetting:
            if phase != .waiting { terminate(OBDIssue("Bluetooth сбросил соединение.")) }
        case .unauthorized: terminate(OBDIssue("Разрешите «Моторографу» доступ к Bluetooth в настройках macOS."))
        case .poweredOff: terminate(OBDIssue("Bluetooth выключен."))
        default: terminate(OBDIssue("Bluetooth LE недоступен на этом Mac."))
        }
    }

    private func includeConnected(_ central: CBCentralManager) {
        for device in central.retrieveConnectedPeripherals(withServices: serviceIDs) {
            guard requestedDevice == nil || requestedDevice == device.identifier else { continue }
            discovery.record(id: device.identifier, cachedName: device.name, connected: true)
            if purpose != .scan { matches[device.identifier] = device }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === manager, phase == .scanning,
              requestedDevice == nil || requestedDevice == device.identifier else { return }
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        discovery.record(id: device.identifier, localName: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
                         cachedName: device.name, rssi: RSSI.intValue, services: services.map(\.uuidString),
                         connectable: advertisementData[CBAdvertisementDataIsConnectable] as? Bool)
        if purpose != .scan { matches[device.identifier] = device }
        if purpose != .scan, requestedDevice == device.identifier,
           discovery.devices[device.identifier]?.connectable == true { finishScan() }
    }

    private func finishScan() {
        guard phase == .scanning, let manager else { return }
        manager.stopScan()
        includeConnected(manager)
        if purpose == .scan {
            let list = discovery.devices.values.sorted(by: BLEAdvertisement.ordered)
            inventory = list.isEmpty ? "Устройства BLE не найдены." : list.map(\.description).joined(separator: "\n")
            finishConnection()
            return
        }
        let device: CBPeripheral
        do {
            let selected = try discovery.resolve(requestedDevice)
            guard let match = matches[selected.id] else { throw OBDIssue("Сканер больше не доступен.") }
            device = match
            deviceIdentifier = selected.id
            lock = try AdapterLease(identifier: selected.id)
        } catch { terminate(error); return }
        matches.removeAll()
        peripheral = device
        device.delegate = self
        phase = .opening
        startDeadline(12, message: "Сканер не подтвердил подключение.")
        manager.connect(device, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect device: CBPeripheral) {
        guard central === manager, device === peripheral, phase == .opening else { return }
        phase = .services
        startDeadline(6, message: "Таймаут поиска сервисов BLE.")
        device.discoverServices(purpose == .inspect ? nil : serviceIDs)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect device: CBPeripheral, error: Error?) {
        guard central === manager, device === peripheral, phase == .opening else { return }
        terminate(error ?? OBDIssue("Не удалось подключиться к сканеру BLE."))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: Error?) {
        guard central === manager, device === peripheral else { return }
        terminate(error ?? OBDIssue("Сканер BLE отключился."))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral device: CBPeripheral,
                        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
        centralManager(central, didDisconnectPeripheral: device, error: error)
    }

    func peripheral(_ device: CBPeripheral, didDiscoverServices error: Error?) {
        guard device === peripheral, phase == .services else { return }
        if let error { terminate(error); return }
        let services = device.services ?? []
        guard !services.isEmpty else { terminate(OBDIssue("Сканер не объявил поддерживаемых сервисов GATT.")); return }
        phase = .characteristics
        startDeadline(12, message: "Таймаут чтения характеристик GATT.")
        inspectedServices = Set(services.map(ObjectIdentifier.init))
        for service in services { device.discoverCharacteristics(nil, for: service) }
    }

    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor found: CBService, error: Error?) {
        guard device === peripheral, phase == .characteristics else { return }
        if let error { terminate(error); return }
        guard inspectedServices.remove(ObjectIdentifier(found)) != nil, inspectedServices.isEmpty else { return }
        let services = device.services ?? []
        do {
            let snapshot = services.map { service in
                BLEProfile.Service(id: service.uuid.uuidString, characteristics:
                    (service.characteristics ?? []).map { ($0.uuid.uuidString, $0.properties) })
            }
            let route = try BLEProfile.resolve(snapshot, automatic: requestedDevice == nil)
            let profile = route.profile
            let name = discovery.devices[device.identifier]?.name ?? "Сканер BLE"
            scannerInfo = ScannerInfo(name: name, transport: "bluetooth_le", service: profile.service,
                                      tx: profile.tx, rx: profile.rx)
            if purpose == .validate { finishConnection(); return }
            if purpose == .telemetry {
                guard let items = services[route.serviceIndex].characteristics else {
                    throw OBDIssue("Сканер изменил характеристики BLE.")
                }
                tx = items[route.txIndex]
                let reader = items[route.rxIndex]
                rx = reader
                writeType = route.writeType
                phase = .subscribing
                startDeadline(15, message: "Сканер не подтвердил подписку. Проверьте сопряжение в macOS.")
                device.setNotifyValue(true, for: reader)
                return
            }
        } catch {
            if purpose != .inspect { terminate(error); return }
            profileError = error.localizedDescription
        }
        if purpose == .inspect {
            var lines = [device.identifier.uuidString]
            for item in device.services ?? [] {
                lines.append("Сервис " + item.uuid.uuidString)
                for c in item.characteristics ?? [] {
                    let flags: [(CBCharacteristicProperties, String)] = [
                        (.read, "read"), (.write, "write"), (.writeWithoutResponse, "writeWithoutResponse"),
                        (.notify, "notify"), (.indicate, "indicate"), (.broadcast, "broadcast"),
                        (.authenticatedSignedWrites, "signedWrite"), (.extendedProperties, "extended"),
                        (.notifyEncryptionRequired, "notifyEncrypted"), (.indicateEncryptionRequired, "indicateEncrypted")
                    ]
                    let names = flags.compactMap { c.properties.contains($0.0) ? $0.1 : nil }
                    lines.append("  " + c.uuid.uuidString + "  " + names.joined(separator: ", "))
                }
            }
            lines.append(profileError ?? "Профиль GATT распознан. Команды не отправлены.")
            inventory = lines.joined(separator: "\n")
            finishConnection()
            return
        }
    }

    func peripheral(_ device: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard device === peripheral, characteristic === rx else { return }
        if let error { terminate(error); return }
        guard characteristic.isNotifying else { terminate(OBDIssue("Уведомления сканера отключились.")); return }
        guard phase == .subscribing else { return }
        finishConnection()
    }

    private func finishConnection() {
        deadline?.cancel()
        deadline = nil
        phase = .ready
        let waiter = connectWaiter
        connectWaiter = nil
        waiter?.resume()
    }

    func peripheral(_ device: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard device === peripheral, phase == .characteristics || invalidatedServices.contains(where: {
            $0.uuid.uuidString == scannerInfo?.service
        }) else { return }
        terminate(OBDIssue("Сканер изменил сервис GATT во время сеанса."))
    }

    func peripheral(_ device: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let stamp = HostInstant.now()
        guard device === peripheral, characteristic === tx, writeType == .withResponse, phase == .ready, let exchange else { return }
        if let error { terminate(error, at: stamp); return }
        exchange.reply.acknowledge()
        completeIfReady(exchange, at: stamp)
    }

    func peripheral(_ device: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let stamp = HostInstant.now()
        guard device === peripheral, characteristic === rx, phase == .ready else { return }
        if let error { terminate(error, at: stamp); return }
        guard let data = characteristic.value, !data.isEmpty else { return }
        guard let exchange, exchange.waitingToSend == nil else {
            if !data.allSatisfy({ [9, 10, 13, 32].contains($0) }) {
                terminate(OBDIssue("Сканер прислал ответ вне ожидаемой команды."), at: stamp)
            }
            return
        }
        do {
            try exchange.reply.append(data, at: stamp)
            completeIfReady(exchange, at: stamp)
        } catch {
            terminate(error, at: stamp)
        }
    }

    private func completeIfReady(_ pending: Exchange, at finished: HostInstant) {
        guard let response = pending.reply.response else { return }
        deadline?.cancel()
        deadline = nil
        exchange = nil
        onExchange?(pending.command, response, nil, pending.reply.timing(finished: finished))
        pending.waiter.resume(returning: response)
    }
}
