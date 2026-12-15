import Foundation

/// Imports observations from a named scanner channel. An HP Tuners CSV has a
/// separate units row, whereas a plain CSV includes units in its column names.
enum AFMScannerLog {
    private enum ScannerError: LocalizedError {
        case format(String)
        case row(Int, String)

        var errorDescription: String? {
            switch self {
            case .format(let reason): return "CSV сканера: \(reason)"
            case .row(let row, let reason): return "CSV сканера, запись \(row): \(reason)"
            }
        }
    }

    private static func key(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static let modeNames = ["cylinder mode", "cylinder deactivation system command"]

    static func recognizes(_ header: [String]?) -> Bool {
        guard let header, let first = header.first else { return false }
        let marker = key(first)
        return marker == "hp tuners csv log file" || marker == "[channel information]" ||
            header.contains { modeNames.contains(key($0)) }
    }

    private struct Columns {
        let mode: Int
        let modeTitle: String
        let count: Int
        let isCommand: Bool
        let elapsed: Int?
        let utc: Int?
        let source: Int?
        var sensors: [(Int, DashChannel, Double)] = []

        init(names: [String], units: [String] = [], hp: Bool = false) throws {
            let headings = names.map(key)
            func only(_ options: [String]) throws -> Int? {
                let found = headings.indices.filter { options.contains(headings[$0]) }
                guard found.count <= 1 else {
                    throw ScannerError.format("Найдены несколько колонок «\(options[0])». Оставьте одну.")
                }
                return found.first
            }
            guard let index = try only(modeNames) else {
                throw ScannerError.format("Нужна колонка Cylinder Mode или Cylinder Deactivation System Command.")
            }
            mode = index
            modeTitle = names[index].trimmingCharacters(in: .whitespacesAndNewlines)
            count = names.count
            isCommand = headings[mode] == "cylinder deactivation system command"
            elapsed = try only(["elapsed_s", "time (s)", "offset (s)"] + (hp ? ["offset"] : []))
            utc = try only(["timestamp_utc"])
            source = try only(["source"])
            guard elapsed != nil || utc != nil else {
                throw ScannerError.format("Нужна колонка elapsed_s, Time (s) или timestamp_utc.")
            }
            let unitRow = units.map(key)
            if let elapsed, headings[elapsed] == "offset",
               !(unitRow.indices.contains(elapsed) && ["s", "sec", "seconds"].contains(unitRow[elapsed])) {
                throw ScannerError.format("Для Offset нужны секунды в строке единиц HP Tuners.")
            }
            for (i, header) in headings.enumerated() {
                let unit = unitRow.indices.contains(i) ? unitRow[i] : ""
                let name = header.hasSuffix(" (sae)") ? String(header.dropLast(6)) : header
                let full = unit.isEmpty ? name : "\(name) (\(unit))"
                let sensor: (DashChannel, Double)
                switch full {
                case "rpm", "engine rpm", "engine rpm (rpm)", "engine speed (rpm)", "rpm (rpm)": sensor = (.rpm, 1)
                case "vehicle speed (km/h)", "vehicle speed (kph)", "speed (km/h)": sensor = (.speed, 1)
                case "vehicle speed (mph)", "speed (mph)": sensor = (.speed, 1.609344)
                case "engine fuel rate (l/h)", "fuel rate (l/h)": sensor = (.fuelRate, 1)
                default: continue
                }
                // Speed and RPM are frequently present for more than one module in an HPT file.
                // Ambiguous context is omitted, without dropping the unambiguous AFM observations.
                sensors.append((i, sensor.0, sensor.1))
            }
            let counts = Dictionary(grouping: sensors, by: { $0.1 }).mapValues(\.count)
            sensors.removeAll { counts[$0.1] != 1 }
        }

        func decode(_ value: String) -> AFMMode {
            switch key(value) {
            case "v8", "v8 mode", "8 cylinder", "8 cylinders", "8 cylinder active", "8 cylinders active": return .v8
            case "v4", "v4 mode", "4 cylinder", "4 cylinders", "4 cylinder active", "4 cylinders active": return .v4
            case "all cylinder", "all cylinders", "all cylinder mode": return isCommand ? .v8 : .unknown
            case "cylinder deactivation", "cylinder deactivation mode": return isCommand ? .v4 : .unknown
            default: return .unknown
            }
        }
    }

    private static func readColumns(_ reader: inout CSVReader) throws -> Columns {
        var first: [String]?
        while let row = try reader.next() {
            if row.contains(where: { !key($0).isEmpty }) { first = row; break }
        }
        guard let first else { throw ScannerError.format("Пустой файл.") }
        let marker = key(first[0])
        if marker != "hp tuners csv log file" && marker != "[channel information]" {
            return try Columns(names: first)
        }

        var inChannels = marker == "[channel information]"
        var names: [String]?
        var units: [String]?
        while let row = try reader.next() {
            let fields = row.map(key)
            let marker = fields[0]
            if marker == "[channel information]" { inChannels = true; continue }
            if marker == "[channel data]" {
                guard let names else {
                    throw ScannerError.format("В Channel Information нет подписанного канала AFM.")
                }
                return try Columns(names: names, units: units ?? [], hp: true)
            }
            guard inChannels, fields.contains(where: { !$0.isEmpty }) else { continue }
            if names == nil && fields.contains(where: { modeNames.contains($0) }) {
                names = row
            } else if names != nil && units == nil {
                units = row
            }
        }
        throw ScannerError.format("Отсутствует секция Channel Data.")
    }

    static func load(_ file: URL, completedRowsOnly: Bool = false) throws -> TripData {
        var csv = try CSVReader(file: file)
        let columns = try readColumns(&csv)
        var timeline = AFMTimeline(), dashboard = DashboardSnapshot(), clock = CSVPacketClock()
        var firstUTC: Int64?, duration = 0.0, rowCount = 0
        var simulated: Bool?
        while let row = try csv.next() {
            if completedRowsOnly && csv.endsOnUnterminatedRow { break }
            if row.count == 1 && key(row[0]).isEmpty { continue }
            rowCount += 1
            guard row.count == columns.count else { throw ScannerError.row(rowCount, "Число колонок не совпадает с заголовком.") }
            func field(_ index: Int?) -> String {
                guard let index, row.indices.contains(index) else { return "" }
                return row[index].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let utc = field(columns.utc)
            let stamp = utc.isEmpty ? nil : clock.parse(utc)
            if !utc.isEmpty && stamp == nil {
                throw ScannerError.row(rowCount, "Неверная временная метка ISO 8601 с часовым поясом.")
            }
            let time: Double
            if columns.elapsed != nil {
                guard let value = Double(field(columns.elapsed)), value.isFinite, value >= 0 else {
                    throw ScannerError.row(rowCount, "Нужны секунды от начала записи.")
                }
                time = value
            } else {
                guard let stamp else { throw ScannerError.row(rowCount, "Пустая метка timestamp_utc.") }
                if firstUTC == nil { firstUTC = stamp.microseconds }
                time = Double(stamp.microseconds - (firstUTC ?? stamp.microseconds)) / 1_000_000
            }
            guard time >= duration else { throw ScannerError.row(rowCount, "Время пошло назад.") }
            guard time <= Double(Int.max / 1000) else { throw ScannerError.row(rowCount, "Слишком большое elapsed_s.") }
            let source: AFMSource
            if columns.source != nil {
                switch key(field(columns.source)) {
                case "ecu": source = .ecu
                case "simulation": source = .simulation
                default: throw ScannerError.row(rowCount, "Источник в колонке source должен быть ecu или simulation.")
                }
            } else {
                source = .ecu
            }
            let isSim = source == .simulation
            guard simulated == nil || simulated == isSim else {
                throw ScannerError.row(rowCount, "В файле смешаны записи сканера и симулятора.")
            }
            simulated = isSim
            duration = time
            timeline.append(AFMEvent(time: time, utc: utc, mode: columns.decode(field(columns.mode)), source: source))
            dashboard.notePacket(at: time, utcMicroseconds: stamp?.microseconds, fractionalDigits: stamp?.digits ?? 0)
            for (index, channel, factor) in columns.sensors {
                let value = Double(field(index)).map { $0 * factor }.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                dashboard.append(Sample(time: time, value: value), to: channel)
            }
        }
        guard rowCount > 0 else { throw ScannerError.format("В файле нет измерений.") }
        var result = TripData(dashboard: dashboard, duration: duration, rowCount: rowCount, reconstructedPower: false)
        result.afm = timeline
        result.afmChannelName = columns.modeTitle
        result.afmSimulated = simulated ?? false
        result.externalAFM = true
        return result
    }
}
