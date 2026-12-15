import Foundation

struct VehiclePreferences {
    private let defaults: UserDefaults
    private let key: String

    init(vehicle: TripVehicle, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let label = vehicle == .unspecified ? "generic" : vehicle.rawValue
        key = "Motorgraph.vehicle.\(label)"
    }

    var profile: OBDProfile? {
        get { defaults.string(forKey: key + ".profile").flatMap(OBDProfile.init(rawValue:)) }
        nonmutating set { defaults.set(newValue?.rawValue, forKey: key + ".profile") }
    }

    var massKG: Double? {
        get {
            guard let stored = defaults.object(forKey: key + ".massKG") as? NSNumber,
                  CFGetTypeID(stored) != CFBooleanGetTypeID() else { return nil }
            let kg = stored.doubleValue
            return kg.isFinite && kg > 0 ? kg : nil
        }
        nonmutating set {
            if let kg = newValue, !kg.isFinite || kg <= 0 { return }
            defaults.set(newValue, forKey: key + ".massKG")
        }
    }

    static func parseMass(_ text: String) -> Double? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: #"^[0-9]+([.,][0-9]+)?$"#, options: .regularExpression) != nil,
              let kg = Double(value.replacingOccurrences(of: ",", with: ".")), kg.isFinite, kg > 0 else { return nil }
        return kg
    }
}

struct VehicleEngineCheck: Identifiable {
    enum Status: String {
        case completed = "Завершено", partial = "Частично", interrupted = "Прервано", unknown = "Нет данных"
    }

    let id: URL
    let started: Date
    let status: Status
    let mil: Bool?
    let stored: [String]?
    let pending: [String]?
    let permanent: [String]?

    private struct Metadata: Decodable {
        let profile, vehicle, started_utc: String
        let simulation: Bool
        let vehicle_source: String?
    }

    private struct Report: Decodable {
        let vehicle: String?
        let simulation: Bool?
        let mil: Bool?
        let stored_count: Int?
        let stored, pending, permanent: [String]?
        let errors: [String: String]?
        let interrupted: String?

        func codes(_ list: [String]?, service: String) -> [String]? {
            guard errors?[service] == nil, let list, list.allSatisfy({
                $0.range(of: #"^[PCBU][0-3][0-9A-F]{3}$"#, options: .regularExpression) != nil && $0 != "P0000"
            }) else { return nil }
            return list
        }
    }

    private init(folder: URL, date: Date, report: Report) {
        id = folder
        started = date
        mil = report.errors?["0101"] == nil ? report.mil : nil
        let codes = report.codes(report.stored, service: "03")
        let mismatch = report.stored_count.map { $0 != codes?.count } ?? false
        stored = mismatch && codes?.isEmpty == true ? nil : codes
        pending = report.codes(report.pending, service: "07")
        permanent = report.codes(report.permanent, service: "0A")
        if report.interrupted != nil { status = .interrupted }
        else if mil == nil && stored == nil && pending == nil && permanent == nil { status = .unknown }
        else if mil == nil || stored == nil || pending == nil || permanent == nil || mismatch
                    || report.errors?.isEmpty == false { status = .partial }
        else { status = .completed }
    }

    static func history(root: URL, vehicle: TripVehicle) throws -> [Self] {
        // Untagged reports may belong to any vehicle. Only a sibling metadata
        // file from a dedicated check establishes the source and vehicle.
        guard vehicle != .unspecified else { return [] }
        let folders: [URL]
        do {
            folders = try FileManager.default.contentsOfDirectory(at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
        } catch CocoaError.fileReadNoSuchFile { return [] }
        let decoder = JSONDecoder()
        var clock = CSVPacketClock()
        func load<T: Decodable>(_ type: T.Type, at file: URL) -> T? {
            guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
            return try? decoder.decode(type, from: Data(contentsOf: file))
        }
        var checks: [Self] = []
        for folder in folders {
            try Task.checkCancellation()
            let file = folder.appendingPathComponent("check_engine.json")
            guard !folder.lastPathComponent.uppercased().hasPrefix("SIM_"),
                  let info = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  info.isDirectory == true, info.isSymbolicLink != true,
                  FileManager.default.fileExists(atPath: file.path),
                  let meta = load(Metadata.self, at: folder.appendingPathComponent("meta.json")),
                  meta.profile == "check_engine", meta.vehicle == vehicle.rawValue, !meta.simulation,
                  meta.vehicle_source == nil || meta.vehicle_source == "manual",
                  let stamp = clock.parse(meta.started_utc),
                  let report = load(Report.self, at: file), report.simulation != true,
                  report.vehicle == nil || report.vehicle == vehicle.rawValue else { continue }
            let date = Date(timeIntervalSince1970: Double(stamp.microseconds) / 1_000_000)
            checks.append(Self(folder: folder, date: date, report: report))
        }
        return checks.sorted { $0.started == $1.started ? $0.id.path < $1.id.path : $0.started > $1.started }
    }
}
