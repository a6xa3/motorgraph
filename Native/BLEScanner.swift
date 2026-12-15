import CoreBluetooth
import Foundation

/// A radio advertisement is only a way to find an adapter. It never authorizes a write.
struct BLEAdvertisement: Identifiable {
    let id: UUID
    let name: String
    var rssi: Int?
    var services: [String] = []
    var connected = false
    var connectable = true

    var choice: ScannerChoice { .ble(id: id, name: name) }
    var isCandidate: Bool {
        let lower = name.lowercased()
        return ["obd", "brom", "elm", "vlink", "vgate", "veepeak", "lelink", "konnwei", "carista", "viecar"]
            .contains(where: lower.contains) || services.contains(where: BLEProfile.services.contains)
    }

    var signal: String {
        if connected { return "Подключён к macOS" }
        if !connectable { return "Без подключения" }
        return rssi.map { "\($0) dBm" } ?? "Сигнал неизвестен"
    }

    var description: String {
        ([id.uuidString, name, signal] + services).joined(separator: "  ")
    }

    static func ordered(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.isCandidate != rhs.isCandidate { return lhs.isCandidate }
        if lhs.rssi != rhs.rssi { return (lhs.rssi ?? -200) > (rhs.rssi ?? -200) }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}

struct BLEDiscovery {
    private(set) var devices: [UUID: BLEAdvertisement] = [:]
    private var explicitNames: [UUID: String] = [:]

    mutating func record(id: UUID, localName: String? = nil, cachedName: String?, rssi: Int? = nil,
                         services: [String] = [], connected: Bool = false, connectable: Bool? = nil) {
        // The advertised name outranks CoreBluetooth's cached name, including on later callbacks.
        if let localName { explicitNames[id] = localName }
        let name = (explicitNames[id] ?? cachedName ?? devices[id]?.name ?? "")
            .components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespaces)
        let old = devices[id]
        devices[id] = BLEAdvertisement(id: id, name: name.isEmpty ? "Без имени" : name,
            rssi: rssi == 127 ? nil : rssi ?? old?.rssi,
            services: Set((old?.services ?? []) + services).sorted(),
            connected: connected || old?.connected == true, connectable: connectable ?? old?.connectable ?? true)
    }

    func resolve(_ requested: UUID?) throws -> BLEAdvertisement {
        if let requested {
            guard let found = devices[requested], found.connected || found.connectable else {
                throw OBDIssue("Выбранный сканер BLE · \(requested.uuidString.suffix(6)) недоступен. Проверьте питание или смените сканер.")
            }
            return found
        }
        let brom = devices.values.filter { $0.name.caseInsensitiveCompare("BROM S10") == .orderedSame }
        guard brom.count == 1, let found = brom.first else {
            throw OBDIssue(brom.isEmpty ? "BROM S10 не найден. Нажмите «Сканер» для выбора устройства."
                                       : "Найдено несколько BROM S10. Выберите конкретный адаптер в разделе «Сканер».")
        }
        guard found.connected || found.connectable else { throw OBDIssue("BROM S10 не принимает подключения.") }
        return found
    }
}

/// Published serial layouts and sources are listed in docs/scanner.md. Match all three UUIDs
/// on one service instance. Never infer a serial route from properties alone.
struct BLEProfile: Equatable {
    let service: String
    let tx: String
    let rx: String

    static let brom = Self(service: "FFF0", tx: "FFF2", rx: "FFF1")
    static let known = [
        brom,
        Self(service: "18F0", tx: "2AF1", rx: "2AF0"),
        Self(service: "FFE0", tx: "FFE1", rx: "FFE1"),
        Self(service: "FFE0", tx: "FFE2", rx: "FFE1"),
        Self(service: "E7810A71-73AE-499D-8C15-FAA9AEF0C3F2",
             tx: "BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F", rx: "BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F"),
        Self(service: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E",
             tx: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E", rx: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    ]
    static let services = Set(known.map(\.service))

    struct Service {
        let id: String
        let characteristics: [(id: String, flags: CBCharacteristicProperties)]
    }

    struct Route {
        let profile: BLEProfile
        let serviceIndex: Int
        let txIndex: Int
        let rxIndex: Int
        let writeType: CBCharacteristicWriteType
    }

    static func resolve(_ services: [Service], automatic: Bool) throws -> Route {
        var matches: [Route] = []
        for (index, service) in services.enumerated() {
            for profile in (automatic ? [brom] : known) where profile.service == service.id {
                let items = service.characteristics
                let writers = items.indices.filter { items[$0].id == profile.tx }
                let readers = items.indices.filter { items[$0].id == profile.rx }
                guard writers.count == 1, let writer = writers.first, readers.count == 1, let reader = readers.first,
                      items[reader].flags.contains(.notify) else { continue }
                let confirmed = items[writer].flags.contains(.write)
                guard confirmed || (!automatic && items[writer].flags.contains(.writeWithoutResponse)) else { continue }
                matches.append(Route(profile: profile, serviceIndex: index, txIndex: writer, rxIndex: reader,
                                     writeType: confirmed ? .withResponse : .withoutResponse))
            }
        }
        guard matches.count == 1, let result = matches.first else {
            throw OBDIssue(matches.isEmpty ? "Нет поддерживаемой пары записи и уведомлений GATT. Команды не отправлены."
                                            : "Найдено несколько каналов GATT. Команды не отправлены.")
        }
        return result
    }
}
