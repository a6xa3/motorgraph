import Foundation

struct TripEntry: Identifiable, Sendable {
    var id: URL { file }
    let file: URL
    let date: Date
    let profile: String
    let scannerLabel: String?
    let recordedVehicle: TripVehicle
    private(set) var vehicle: TripVehicle
    var simulated: Bool

    init(file: URL) {
        self.init(file: file, metadata: TripMetadata.preview(file, resolveSidecar: true) ?? TripMetadata())
    }

    private init(file: URL, metadata: TripMetadata) {
        self.file = file.standardizedFileURL
        let folder = file.deletingLastPathComponent()
        let meta = metadata.values
        recordedVehicle = metadata.vehicle
        vehicle = metadata.vehicle
        simulated = metadata.simulated
        if !metadata.simulated, let name = meta["device_name"] as? String, !name.isEmpty,
           let key = meta["device"] as? String, let id = UUID(uuidString: key) {
            switch meta["transport"] as? String {
            case "bluetooth_le": scannerLabel = ScannerChoice.ble(id: id, name: name).label
            case "bluetooth_spp": scannerLabel = name + " · SPP"
            default: scannerLabel = nil
            }
        } else { scannerLabel = nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let rawDate = meta["started_utc"] as? String ?? ""
        date = formatter.date(from: rawDate) ?? ISO8601DateFormatter().date(from: rawDate)
            ?? (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? Date.distantPast
        let profiles = ["analysis": "Анализ двигателя", "basic": "Основные параметры",
                        "thermostat": OBDProfile.thermostat.title,
                        "extended": "Расширенный OBD-II", "load": "Нагрузка", "fuel": "Смесь",
                        "pressure": "Давление", "live": "Телеметрия", "obd_inventory": "Опрос блоков"]
        let key = meta["profile"] as? String ?? ""
        profile = profiles[key] ?? (file.lastPathComponent == "measurements.csv" ?
                                    folder.lastPathComponent : file.deletingPathExtension().lastPathComponent)
    }

    // Older recordings have no vehicle label. Keep user annotations local to
    // this Mac and include the start date so replacing a file invalidates its tag.
    private var tagKey: String { "TripVehicle.\(date.timeIntervalSince1970.bitPattern).\(file.path)" }

    mutating func restoreVehicle(defaults: UserDefaults) {
        guard recordedVehicle == .unspecified else { return }
        vehicle = defaults.string(forKey: tagKey).flatMap(TripVehicle.init(rawValue:)) ?? .unspecified
    }

    mutating func assignVehicle(_ value: TripVehicle, defaults: UserDefaults) {
        guard recordedVehicle == .unspecified else { return }
        vehicle = value
        defaults.set(value == .unspecified ? nil : value.rawValue, forKey: tagKey)
    }

    static func list(at url: URL) throws -> [TripEntry] {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        guard isDirectory.boolValue else { return [TripEntry(file: url)] }
        func regular(_ file: URL) -> Bool {
            (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        let own = url.appendingPathComponent("measurements.csv")
        if regular(own) { return [TripEntry(file: own)] }
        let children = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                  options: [.skipsHiddenFiles])
        let entries = children.compactMap { child -> TripEntry? in
            let csv: URL
            if (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                csv = child.appendingPathComponent("measurements.csv")
            } else {
                guard child.pathExtension.lowercased() == "csv" else { return nil }
                csv = child
            }
            guard regular(csv), let metadata = TripMetadata.preview(csv) else { return nil }
            return TripEntry(file: csv, metadata: metadata)
        }
        return entries.sorted { $0.date == $1.date ? $0.file.path < $1.file.path : $0.date > $1.date }
    }
}
