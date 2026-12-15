import Foundation

enum TripVehicle: String, CaseIterable {
    case unspecified = ""
    case audiQ3 = "audi-q3"
    case escalade

    var title: String {
        switch self {
        case .unspecified: return "Без отметки"
        case .audiQ3: return "Audi Q3 8U"
        case .escalade: return "Cadillac Escalade 2016"
        }
    }
}

enum Signal: String, CaseIterable {
    case power, rpm, lambda, rail

    fileprivate var channel: DashChannel {
        switch self {
        case .power: return .power
        case .rpm: return .rpm
        case .lambda: return .lambda
        case .rail: return .rail
        }
    }
}

struct Sample {
    let time: Double
    let value: Double?
    var packetIndex: Int? = nil

    fileprivate func freshValue(at cursor: Double) -> Double? {
        guard time <= cursor, cursor - time <= 1 else { return nil }
        return value
    }
}

/// Gasoline energy model used for both new recordings and legacy CSV replay.
/// Rates are in g/s (MAF) or L/h (ECU fuel rate). Power is metric horsepower.
struct NativePowerEstimate {
    let mafPower: Double?
    let mafStatus: String
    let mafFuelRate: Double?
    let ecuPower: Double?
    let ecuStatus: String
    let power: Double?
    let source: String?
    let status: String

    init(at time: Double, inputs: [Int: Sample]) {
        func horsepower(_ gramsPerSecond: Double) -> Double {
            gramsPerSecond * 43 * 0.30 / 0.73549875
        }
        func air() -> (Double?, Double?, String) {
            guard let air = inputs[0x10], let maf = air.value else { return (nil, nil, "no_maf") }
            guard air.freshValue(at: time) != nil else { return (nil, nil, "stale_maf") }
            // Without a wideband sensor the ECU's own target is the only λ there is. A failed sensor is not replaced.
            guard let oxygen = inputs[0x34] ?? inputs[0x44], let ratio = oxygen.value else { return (nil, nil, "no_lambda") }
            guard oxygen.freshValue(at: time) != nil else { return (nil, nil, "stale_lambda") }
            guard abs(air.time - oxygen.time) <= 0.250 + 1e-9 else { return (nil, nil, "unsynced_maf_lambda") }
            guard maf.isFinite, maf > 0 else { return (nil, nil, "no_maf") }
            guard maf < 655.35 else { return (nil, nil, "maf_limit") }
            // Trucks of this family report targets like 0.24 for a moment, an engine does not run on them.
            let plausible = inputs[0x34] == nil ? 0.7...1.2 : 0.01...1.98
            guard ratio.isFinite, plausible.contains(ratio) else { return (nil, nil, "lambda_limit") }
            let grams = maf / (14.7 * ratio)
            return (horsepower(grams), grams * 3600 / 745, "ok")
        }
        func fuel() -> (Double?, String) {
            guard let sample = inputs[0x5E], let rate = sample.value else { return (nil, "no_fuel_rate") }
            guard sample.freshValue(at: time) != nil else { return (nil, "stale_fuel_rate") }
            guard rate.isFinite, (0..<3276.75).contains(rate) else { return (nil, "fuel_rate_limit") }
            return (horsepower(rate * 745 / 3600), rate == 0 ? "zero_fuel_rate" : "ok")
        }
        (mafPower, mafFuelRate, mafStatus) = air()
        (ecuPower, ecuStatus) = fuel()
        let rpm = inputs[0x0C]?.freshValue(at: time)
        let speed = inputs[0x0D]?.freshValue(at: time)
        if let rpm, rpm.isFinite, rpm >= 0 {
            if rpm == 0 {
                (power, source, status) = (nil, nil, "engine_off")
            } else if ecuStatus == "zero_fuel_rate" {
                (power, source, status) = (nil, nil, "zero_fuel_rate")
            } else if rpm <= 1200 && !(speed.map { $0.isFinite && $0 >= 0 } ?? false) {
                (power, source, status) = (nil, nil, "low_rpm_context")
            } else if rpm <= 1200 && speed == 0 {
                (power, source, status) = (nil, nil, "idle")
            } else if let ecuPower {
                (power, source, status) = (ecuPower, "fuel_rate", "ok")
            } else if let mafPower {
                (power, source, status) = (mafPower, inputs[0x34] == nil ? "maf_commanded_lambda" : "maf_lambda", "ok")
            } else {
                let reason = mafStatus == "no_maf" && ecuStatus != "no_fuel_rate" ? ecuStatus : mafStatus
                (power, source, status) = (nil, nil, reason)
            }
        } else {
            (power, source, status) = (nil, nil, "no_rpm")
        }
    }
}

/// Only the native measurements file owns the recording folder's metadata.
/// A detached CSV still carries its own simulation marker.
struct TripMetadata {
    let values: [String: Any]
    let simulated: Bool
    var vehicle: TripVehicle { TripVehicle(rawValue: values["vehicle"] as? String ?? "") ?? .unspecified }
    var calibration: EngineCalibration? {
        guard let object = values["engine_calibration"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(EngineCalibration.self, from: data)
    }

    init(measurements: URL? = nil, simulated: Bool = false) {
        let folder = measurements?.deletingLastPathComponent()
        if measurements?.lastPathComponent == "measurements.csv", let folder,
           let data = try? Data(contentsOf: folder.appendingPathComponent("meta.json")),
           let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            values = meta
        } else {
            values = [:]
        }
        self.simulated = simulated || values["simulation"] as? Bool == true
            || folder?.lastPathComponent.hasPrefix("SIM_") == true
    }

    static func isSidecar(_ file: URL, _ header: [String]?) -> Bool {
        file.lastPathComponent == "afm.csv" && header == ["timestamp_utc", "elapsed_s", "mode", "source"]
    }

    static func preview(_ file: URL, resolveSidecar: Bool = false) -> TripMetadata? {
        guard var csv = try? CSVReader(file: file, preview: true), let header = try? csv.next() else { return nil }
        func simulatedSource(_ index: Int?) -> Bool {
            guard let index else { return false }
            // Legacy logs may start with a failed request rather than a received packet.
            while let row = try? csv.next() {
                guard row.indices.contains(index) else { continue }
                switch row[index].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "simulated", "simulation": return true
                case "host_received", "ecu": return false
                default: continue
                }
            }
            return false
        }
        if let columns = try? TripColumns(header) {
            let simulated = columns.simulationMarker || simulatedSource(columns.timestampSource)
            return TripMetadata(measurements: file, simulated: simulated)
        }
        if resolveSidecar && isSidecar(file, header) {
            return preview(file.deletingLastPathComponent().appendingPathComponent("measurements.csv"))
        }
        guard AFMScannerLog.recognizes(header) else { return nil }
        let index = header.firstIndex { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "source" }
        return TripMetadata(simulated: simulatedSource(index))
    }
}

struct TripReadQuality {
    struct ErrorWindow {
        let start: Double
        let channel: DashChannel
        let packets: Int
    }

    var invalidReadings = 0
    var affectedPackets = 0
    var canErrorPackets = 0
    var worstTenSeconds: ErrorWindow?
    var skippedRows = 0
    var lastError: String?
    var medianResponseMS: Double?
    var p95ResponseMS: Double?
}

struct TripData {
    let dashboard: DashboardSnapshot
    let duration: Double
    let rowCount: Int
    let reconstructedPower: Bool
    var quality = TripReadQuality()
    var analysis: TripAnalysis?
    var cadence: [TripCadence] = []
    var acceleration: AccelerationAnalysis?
    var fuel: TripFuel?
    var recordedMassKG: Double?
    var profile: OBDProfile? = nil
    var calibration: EngineCalibration? = nil
    var afm: AFMTimeline? = nil
    var afmSimulated = false
    var afmError: String?
    var externalAFM = false
    var afmChannelName: String?

    var peak: Sample? { dashboard.peak(.power) }
    var series: [Signal: [Sample]] {
        var output: [Signal: [Sample]] = [:]
        for signal in Signal.allCases { output[signal] = dashboard.series[signal.channel] }
        return output
    }

    func reading(_ signal: Signal, at time: Double) -> Double? {
        dashboard.lastSample(signal.channel, at: time)?.freshValue(at: time)
    }

    static func load(_ file: URL, includeAnalysis: Bool = true) throws -> TripData {
        var csv = try CSVReader(file: file)
        let header = try csv.next()
        guard let columns = try? TripColumns(header) else {
            // An AFM sidecar belongs to the adjacent native recording.
            if TripMetadata.isSidecar(file, header) {
                return try load(file.deletingLastPathComponent().appendingPathComponent("measurements.csv"), includeAnalysis: includeAnalysis)
            }
            guard AFMScannerLog.recognizes(header) else { throw TripReadError.invalidHeader }
            return try AFMScannerLog.load(file)
        }
        var archive = TripBuilder(reconstruct: columns.powerStatus == nil, reconstructFuel: columns.mafFuel == nil)
        let metadata = TripMetadata(measurements: file, simulated: columns.simulationMarker)
        var simulated = metadata.simulated
        if let pids = metadata.values["supported_mode01"] as? [Int] { archive.dashboard.setSupportedMode01(Set(pids)) }
        var packet: Packet?
        var count = 0
        var quality = TripReadQuality()
        var packetHasError = false
        var packetHasCANError = false
        var failures = ArraySlice<(time: Double, channel: DashChannel)>()
        var responseTimes = [Double]()
        while let fields = try csv.next() {
            guard fields.count == columns.count,
                  let time = number(fields[columns.elapsed]), time >= 0, time <= Double(Int.max / 1000),
                  let pid = Int(fields[columns.pid], radix: 16), pid >= 0,
                  time >= (packet?.time ?? 0),
                  let field = archive.register(pid: pid, name: columns.name.map { fields[$0] } ?? "",
                                               unit: columns.unit.map { fields[$0] } ?? "") else {
                quality.skippedRows += 1
                continue
            }

            let source = columns.timestampSource.map { fields[$0] }
            if source == "simulated" { simulated = true }
            let exchangeID = columns.exchangeID.flatMap { fields[$0].isEmpty ? nil : fields[$0] }
            let stamp = columns.stamp.map { fields[$0] } ?? ""
            if packet?.time != time || packet?.stamp != stamp
                || packet?.timestampSource != source || packet?.exchangeID != exchangeID {
                if let previous = packet { archive.append(previous) }
                packet = Packet(time: time, stamp: stamp, timestampSource: source, exchangeID: exchangeID)
                // One time per exchange, regardless of how many PIDs shared the reply.
                if exchangeID != nil, let index = columns.responseMS, let ms = number(fields[index]), ms >= 0 {
                    responseTimes.append(ms)
                }
                packetHasError = false
                packetHasCANError = false
            }
            let measurement = fields[columns.status] == "ok" ? number(fields[columns.value]) : nil
            if measurement == nil {
                quality.invalidReadings += 1
                if !packetHasError {
                    packetHasError = true
                    quality.affectedPackets += 1
                    // First failure in each packet, even for legacy CSV without exchange_id.
                    // The window is half-open. Keep the earliest interval on a tie.
                    while let first = failures.first, time - first.time >= 10 { failures.removeFirst() }
                    failures.append((time, field.channel))
                    if let first = failures.first, failures.count > (quality.worstTenSeconds?.packets ?? 0) {
                        quality.worstTenSeconds = .init(start: first.time, channel: first.channel, packets: failures.count)
                    }
                }
                let status = fields[columns.status]
                if status == "CAN ERROR" && !packetHasCANError {
                    quality.canErrorPackets += 1
                    packetHasCANError = true
                }
                quality.lastError = status == "ok" || status.isEmpty ? "Нет числового значения" : status
            }
            packet?.measurements[field.key] = Sample(time: time, value: measurement)
            if let powerStatus = columns.powerStatus, let powerValue = columns.powerValue,
               !fields[powerStatus].isEmpty {
                let output = fields[powerStatus] == "ok" ? number(fields[powerValue]) : nil
                packet?.savedPower = Sample(time: time, value: output.flatMap { $0 >= 0 ? $0 : nil })
                packet?.powerSource = columns.powerSource.map { fields[$0] }
                if let fuel = columns.mafFuel {
                    let value = number(fields[fuel]).flatMap { $0 >= 0 ? $0 : nil }
                    packet?.savedFuel = Sample(time: time, value: value)
                }
            }
            count += 1
        }
        guard let last = packet else { throw TripReadError.empty }
        archive.append(last)
        if !responseTimes.isEmpty {
            responseTimes.sort()
            let n = responseTimes.count
            quality.medianResponseMS = responseTimes[(n - 1) / 2] / 2 + responseTimes[n / 2] / 2
            quality.p95ResponseMS = responseTimes[n - n / 20 - 1]
        }
        var afm: AFMTimeline?, afmError: String?
        if metadata.vehicle == .escalade {
            do {
                let journal = try AFMJournal.load(folder: file.deletingLastPathComponent())
                if let first = journal.events.first, (first.source == .simulation) != simulated {
                    throw TripReadError.inconsistentAFM
                }
                afm = journal
            } catch { afm = AFMTimeline(); afmError = error.localizedDescription }
        }
        let end = max(last.time, afm?.events.last?.time ?? 0)
        let kg = (metadata.values["vehicle_mass_kg"] as? NSNumber).flatMap {
            CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite && $0.doubleValue > 0 ? $0.doubleValue : nil
        }
        return TripData(dashboard: archive.dashboard, duration: end, rowCount: count,
                        reconstructedPower: archive.restoredPower && archive.dashboard.peak(.power) != nil,
                        quality: quality, analysis: includeAnalysis ? TripAnalysis(archive.dashboard) : nil,
                        cadence: includeAnalysis ? TripCadence.report(archive.dashboard) : [],
                        acceleration: includeAnalysis ? AccelerationAnalysis(snapshot: archive.dashboard) : nil,
                        fuel: includeAnalysis ? TripFuel(archive.dashboard) : nil,
                        recordedMassKG: kg,
                        profile: (metadata.values["profile"] as? String).flatMap(OBDProfile.init(rawValue:)),
                        calibration: metadata.calibration,
                        afm: afm, afmSimulated: simulated, afmError: afmError)
    }
}

private struct TripColumns {
    let count, elapsed, pid, status, value: Int
    let stamp, powerStatus, powerValue, powerSource, mafFuel, name, unit, timestampSource, exchangeID: Int?
    let simulationMarker: Bool
    let responseMS: Int?

    init(_ header: [String]?) throws {
        guard let header, Set(header).count == header.count else { throw TripReadError.invalidHeader }
        let index = Dictionary(uniqueKeysWithValues: header.enumerated().map { ($1, $0) })
        func required(_ name: String) throws -> Int {
            guard let column = index[name] else { throw TripReadError.invalidHeader }
            return column
        }
        count = header.count
        stamp = index["timestamp_utc"]
        elapsed = try required("elapsed_s")
        pid = try required("pid")
        status = try required("status")
        value = try required("value")
        powerStatus = index["power_status"]
        powerValue = index["power_estimate_ps"]
        powerSource = index["power_source"]
        mafFuel = index["maf_fuel_lph"]
        name = index["parameter"]
        unit = index["unit"]
        timestampSource = index["timestamp_source"]
        exchangeID = index["exchange_id"]
        responseMS = index["response_time_ms"]
        // LiveRecording adds this column exclusively to simulator output.
        simulationMarker = index["simulation"] != nil
        guard (powerStatus == nil) == (powerValue == nil) else { throw TripReadError.invalidHeader }
    }
}

private func number(_ text: String) -> Double? {
    guard let value = Double(text), value.isFinite else { return nil }
    return value
}

/// Parse logger ISO timestamps in integer microseconds, keeping the declared
/// precision. Calendar conversion is shared by all packets from the same day.
struct CSVPacketClock {
    private var dayKey = 0
    private var midnight: Int64 = 0
    private let calendar: Calendar = {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = .gmt
        return result
    }()

    mutating func parse(_ text: String) -> (microseconds: Int64, digits: Int)? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 20, bytes[4] == 45, bytes[7] == 45, [84, 116, 32].contains(bytes[10]),
              bytes[13] == 58, bytes[16] == 58 else { return nil }
        func integer(_ start: Int, _ width: Int) -> Int? {
            guard start + width <= bytes.count else { return nil }
            var value = 0
            for byte in bytes[start..<(start + width)] {
                guard (48...57).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        guard let year = integer(0, 4), year > 0, let month = integer(5, 2), (1...12).contains(month),
              let day = integer(8, 2), (1...31).contains(day),
              let hour = integer(11, 2), hour < 24, let minute = integer(14, 2), minute < 60,
              let second = integer(17, 2), second < 60 else { return nil }
        var i = 19, digits = 0, micros = 0
        if bytes[i] == 46 || bytes[i] == 44 {
            i += 1
            while i < bytes.count, (48...57).contains(bytes[i]) {
                if digits < 6 { micros = micros * 10 + Int(bytes[i] - 48); digits += 1 }
                i += 1
            }
            guard digits > 0 else { return nil }
            for _ in digits..<6 { micros *= 10 }
        }
        guard i < bytes.count else { return nil }
        var offset = 0
        switch bytes[i] {
        case 90, 122:
            guard i + 1 == bytes.count else { return nil }
        case 43, 45:
            let zoneLength = bytes.count - i
            guard [3, 5, 6].contains(zoneLength), zoneLength != 6 || bytes[i + 3] == 58,
                  let h = integer(i + 1, 2), h < 24,
                  let m = zoneLength == 3 ? 0 : integer(bytes.count - 2, 2), m < 60 else { return nil }
            offset = (bytes[i] == 43 ? 1 : -1) * (h * 3600 + m * 60)
        default: return nil
        }
        let key = year * 10_000 + month * 100 + day
        if dayKey != key {
            let components = DateComponents(year: year, month: month, day: day)
            guard components.isValidDate(in: calendar), let date = calendar.date(from: components) else { return nil }
            dayKey = key
            midnight = Int64(date.timeIntervalSince1970.rounded())
        }
        let seconds = midnight + Int64(hour * 3600 + minute * 60 + second - offset)
        return (seconds * 1_000_000 + Int64(micros), digits)
    }
}

private struct Packet {
    let time: Double
    let stamp: String
    let timestampSource: String?
    let exchangeID: String?
    var measurements: [Int: Sample] = [:]
    var savedPower: Sample?
    var savedFuel: Sample?
    var powerSource: String?
}

private struct TripBuilder {
    let reconstruct: Bool
    let reconstructFuel: Bool
    var dashboard = DashboardSnapshot()
    private var channels: [Int: DashChannel] = [:]
    private var clock = CSVPacketClock()
    private var recent: [Int: Sample] = [:]
    private(set) var restoredPower = false

    init(reconstruct: Bool, reconstructFuel: Bool) {
        self.reconstruct = reconstruct
        self.reconstructFuel = reconstructFuel
    }

    mutating func register(pid: Int, name: String, unit: String) -> (key: Int, channel: DashChannel)? {
        guard let channel = DashChannel.from(pid: pid, name: name, unit: unit) else { return nil }
        // Distinguish the two Mode 06 tests even when they share one exchange.
        // Keep 24 and 34 separate until append() chooses the measured lambda.
        let key = pid == 0x24 ? pid : channel.id
        if channels[key] == nil { channels[key] = channel }
        return (key, channel)
    }

    mutating func append(_ packet: Packet) {
        let wall = clock.parse(packet.stamp)
        dashboard.notePacket(at: packet.time, utcMicroseconds: wall?.microseconds, source: packet.timestampSource,
                             fractionalDigits: wall?.digits ?? 0)
        let rows = packet.measurements
        for (pid, sample) in rows where pid != 0x24 && pid != 0x34 {
            if let channel = channels[pid] {
                dashboard.append(Sample(time: sample.time, value: sample.value.map { $0 * channel.scale }), to: channel)
            }
        }
        dashboard.updateAirPerRevolution()
        let primary = rows[0x34]
        let oxygen = primary?.value != nil ? primary : (rows[0x24] ?? primary)
        if let oxygen { dashboard.append(oxygen, to: .lambda) }

        var inputsChanged = oxygen != nil
        if let oxygen { recent[0x34] = oxygen }
        for pid in [0x0C, 0x0D, 0x10, 0x5E, 0x44] {
            if let sample = rows[pid] {
                recent[pid] = sample
                inputsChanged = true
            }
        }
        var power = packet.savedPower
        var fuel = packet.savedFuel
        // Versions before 0.12 saved empty estimates for a car without a wideband sensor.
        let commanded = recent[0x34] == nil && recent[0x44] != nil
        if (reconstruct || reconstructFuel || commanded) && inputsChanged {
            let model = NativePowerEstimate(at: packet.time, inputs: recent)
            if reconstruct || (commanded && power?.value == nil) {
                power = Sample(time: packet.time, value: model.power)
                restoredPower = restoredPower || model.power != nil
            }
            if reconstructFuel || (commanded && fuel?.value == nil) { fuel = Sample(time: packet.time, value: model.mafFuelRate) }
        }
        if packet.powerSource?.hasPrefix("maf_") == true, power?.value != nil, pairedAir(at: packet.time) == nil {
            power = Sample(time: packet.time, value: nil)
        }
        if fuel?.value != nil, pairedAir(at: packet.time) == nil { fuel = Sample(time: packet.time, value: nil) }
        if let power { dashboard.append(power, to: .power) }
        if let fuel { dashboard.append(fuel, to: .mafFuel) }
    }

    private func pairedAir(at time: Double) -> (maf: Double, lambda: Double)? {
        guard let air = recent[0x10], let oxygen = recent[0x34] ?? recent[0x44],
              let maf = air.freshValue(at: time), maf > 0, maf < 655.35,
              let lambda = oxygen.freshValue(at: time), lambda > 0, lambda < 1.99,
              abs(air.time - oxygen.time) <= 0.250 + 1e-9 else { return nil }
        return (maf, lambda)
    }

}

private enum TripReadError: LocalizedError {
    case invalidHeader, empty, invalidCSV, inconsistentAFM

    var errorDescription: String? {
        switch self {
        case .invalidHeader: return "В файле нет заголовка измерений поездки."
        case .empty: return "В файле пока нет строк измерений с корректным временем и PID."
        case .invalidCSV: return "Нарушено экранирование полей CSV."
        case .inconsistentAFM: return "В журнале AFM и измерениях разные источники данных."
        }
    }
}

struct CSVReader {
    private let data: Data
    private var offset: Int
    var endsOnUnterminatedRow: Bool { offset == data.count && data.last != 10 && data.last != 13 }

    init(file: URL, preview: Bool = false) throws {
        if preview {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            // Keep the first data row when available in the header's buffer. Never scan
            // the entire recording just to populate the library.
            var prefix = Data()
            var quoted = false
            headerLoop: while let chunk = try handle.read(upToCount: 4096), !chunk.isEmpty {
                prefix.append(chunk)
                for byte in chunk {
                    if byte == 34 { quoted.toggle() }
                    if !quoted, byte == 13 || byte == 10 { break headerLoop }
                }
            }
            data = prefix
        } else {
            data = try Data(contentsOf: file, options: .mappedIfSafe)
        }
        offset = data.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
    }

    // Both native and legacy CSVs permit embedded commas, quotes and newlines.
    mutating func next() throws -> [String]? {
        guard offset < data.count else { return nil }
        var fields: [String] = []
        var bytes: [UInt8] = []
        var quoted = false
        var closed = false
        while offset < data.count {
            let byte = data[offset]
            offset += 1
            if quoted {
                if byte != 34 {
                    bytes.append(byte)
                } else if offset < data.count, data[offset] == 34 {
                    bytes.append(34)
                    offset += 1
                } else {
                    quoted = false
                    closed = true
                }
            } else if byte == 44 || byte == 13 || byte == 10 {
                fields.append(String(decoding: bytes, as: UTF8.self))
                bytes.removeAll(keepingCapacity: true)
                closed = false
                if byte != 44 {
                    if byte == 13, offset < data.count, data[offset] == 10 { offset += 1 }
                    return fields
                }
            } else if byte == 34, bytes.isEmpty, !closed {
                quoted = true
            } else {
                guard !closed, byte != 34 else { throw TripReadError.invalidCSV }
                bytes.append(byte)
            }
        }
        // A writer may still be appending the last line to an active recording.
        if quoted { return nil }
        fields.append(String(decoding: bytes, as: UTF8.self))
        return fields
    }
}
