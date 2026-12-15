import Foundation

struct ScannerInfo: Equatable {
    let name: String
    let transport: String
    var service: String? = nil
    var tx: String? = nil
    var rx: String? = nil
}

enum ScannerChoice: Codable, Equatable, Identifiable {
    case automatic
    case ble(id: UUID, name: String)
    case classic(address: String, name: String)

    var id: String {
        switch self {
        case .automatic: return "auto"
        case .ble(let id, _): return id.uuidString
        case .classic(let address, _): return address
        }
    }

    var name: String {
        switch self {
        case .automatic: return "BROM S10"
        case .ble(_, let name), .classic(_, let name): return name
        }
    }

    var label: String {
        switch self {
        case .automatic: return "BROM S10 · авто"
        case .ble: return "\(name) · BLE · \(id.suffix(6))"
        case .classic: return "\(name) · SPP · \(id.suffix(5))"
        }
    }

    var bleID: UUID? {
        if case .ble(let id, _) = self { return id }
        return nil
    }

    var isClassic: Bool {
        if case .classic = self { return true }
        return false
    }

    @MainActor func transport(scanSeconds: Double) -> any OBDTransport {
        switch self {
        case .automatic, .ble: return BLETransport(device: bleID, scanSeconds: scanSeconds)
        case .classic(let address, _): return ClassicTransport(address: address)
        }
    }

    private static let key = "Motorgraph.ScannerChoice.v1"

    static func saved(in defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let choice = try? JSONDecoder().decode(Self.self, from: data) else { return .automatic }
        return choice
    }

    func save(in defaults: UserDefaults) {
        if self == .automatic { defaults.removeObject(forKey: Self.key) }
        else { defaults.set(try? JSONEncoder().encode(self), forKey: Self.key) }
    }
}
