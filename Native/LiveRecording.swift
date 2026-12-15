import Foundation

@MainActor
final class LiveRecording {
    let folder: URL
    private let started: HostInstant
    private let vehicle: TripVehicle
    private let simulated: Bool
    private let profile: String
    private let massKG: Double?
    private var exchangeCount = 0
    private var raw: FileHandle?
    private var csv: FileHandle?
    private var recent: [Int: Sample] = [:]
    private var deviceID: UUID?
    private var scannerInfo: ScannerInfo?
    private var engineRequestID: String?
    private var calibration: EngineCalibration?
    private var supportedMode01: Set<Int>?
    private static let powerInputs = [0x10, 0x5E, 0x0C, 0x0D, 0x34, 0x24, 0x44]

    private static let columns = [
        "timestamp_utc", "elapsed_s", "pid", "parameter", "value", "unit", "status",
        "fuel_power_estimate_ps", "fuel_power_status", "measured_lambda_age_s",
        "power_estimate_ps", "power_source", "power_status", "power_from_ecu_fuel_ps",
        "ecu_fuel_status", "maf_fuel_lph", "power_from_maf_ps", "maf_power_status",
        "exchange_id", "timestamp_source", "sent_at", "received_at", "finished_at", "response_time_ms"
    ]
    struct RecordedExchange {
        let id: Int
        let command: String
        let event: HostInstant
        let timestamp: String
        let source: String
        let sentAt: String
        let receivedAt: String?
        let finishedAt: String
        let responseMS: Double?

        init(id: Int, command: String, timing: OBDExchangeTime, succeeded: Bool, simulated: Bool = false) {
            self.id = id
            self.command = command
            sentAt = timing.sent.utc
            receivedAt = timing.received?.utc
            finishedAt = timing.finished.utc
            responseMS = timing.received.map { $0.seconds(since: timing.sent) * 1000 }
            if succeeded, let received = timing.received, let receivedAt {
                (event, timestamp, source) = (received, receivedAt, simulated ? "simulated" : "host_received")
            } else {
                (event, timestamp, source) = (timing.finished, finishedAt, "host_finished")
            }
        }

        func belongs(to request: String) -> Bool {
            // The adapter may receive a trailing ELM line-count hint.
            command.split(separator: " ").first.map(String.init) == request
        }
    }

    init(root: URL, started: HostInstant = .now(), vehicle: TripVehicle = .unspecified,
         simulated: Bool = false, profile: String = "live", reportKind: String? = nil, massKG: Double? = nil) throws {
        self.started = started
        self.simulated = simulated
        self.profile = reportKind ?? profile
        self.massKG = massKG.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.vehicle = vehicle
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.dateFormat = "yyyyMMdd_HHmmss"
        let prefix = local.string(from: Date(timeIntervalSince1970: Double(started.unixMicroseconds) / 1_000_000))
        let name = (simulated ? "SIM_" : "") + "\(prefix)_\(UUID().uuidString.prefix(8))_\(reportKind ?? "live")"
        folder = root.appendingPathComponent(name, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            let rawURL = folder.appendingPathComponent("raw.jsonl")
            let csvURL = folder.appendingPathComponent("measurements.csv")
            try Data().write(to: rawURL, options: .withoutOverwriting)
            raw = try FileHandle(forWritingTo: rawURL)
            if reportKind == nil {
                let columns = Self.columns + (simulated ? ["simulation"] : [])
                try Data((columns.joined(separator: ",") + "\r\n").utf8).write(to: csvURL, options: .withoutOverwriting)
                csv = try FileHandle(forWritingTo: csvURL)
                try csv?.seekToEnd()
            }
            try writeMetadata()
        } catch {
            close()
            try? files.removeItem(at: folder)
            throw error
        }
    }

    func setDevice(_ id: UUID, info: ScannerInfo? = nil) throws {
        guard raw != nil else { throw CocoaError(.fileWriteUnknown) }
        deviceID = id
        scannerInfo = info
        try writeMetadata()
    }

    func setSupportedMode01(_ pids: Set<Int>) throws {
        supportedMode01 = pids
        try writeMetadata()
    }

    func setEngineAddress(_ requestID: String) throws {
        engineRequestID = requestID
        try writeMetadata()
    }

    func setCalibration(_ value: EngineCalibration) throws {
        guard raw != nil else { throw CocoaError(.fileWriteUnknown) }
        calibration = value
        try writeMetadata()
    }

    private func writeMetadata() throws {
        var metadata: [String: Any] = [
            "profile": profile, "simulation": simulated, "recorder": "native",
            "device": deviceID?.uuidString as Any? ?? NSNull(),
            "tx": scannerInfo?.tx as Any? ?? NSNull(), "rx": scannerInfo?.rx as Any? ?? NSNull(),
            "started_utc": started.utc, "elapsed_origin_utc": started.utc,
            "elapsed_origin": "recording_start", "timezone": TimeZone.current.identifier
        ]
        if vehicle != .unspecified {
            metadata["vehicle"] = vehicle.rawValue
            metadata["vehicle_source"] = simulated ? "simulation" : "manual"
        }
        if let engineRequestID {
            metadata["obd_request_id"] = engineRequestID
            metadata["obd_response_id"] = "7E8"
        }
        if let scannerInfo {
            metadata["device_name"] = scannerInfo.name
            metadata["transport"] = scannerInfo.transport
            metadata["service"] = scannerInfo.service
        }
        if let massKG { metadata["vehicle_mass_kg"] = massKG }
        if let supportedMode01 { metadata["supported_mode01"] = supportedMode01.sorted() }
        if let calibration {
            metadata["engine_calibration"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(calibration))
        }
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent("meta.json"), options: .atomic)
    }

    func exchange(_ command: String, _ response: String, _ error: String?,
                  timing: OBDExchangeTime) throws -> RecordedExchange {
        guard let raw else { throw CocoaError(.fileWriteUnknown) }
        let receipt = RecordedExchange(id: exchangeCount + 1, command: command, timing: timing,
                                       succeeded: error == nil, simulated: simulated)
        var row: [String: Any] = [
            "exchange_id": receipt.id, "command": command, "response": response,
            "error": error as Any? ?? NSNull(), "sent_at": receipt.sentAt,
            "finished_at": receipt.finishedAt, "timestamp_source": receipt.source,
            "elapsed_s": receipt.event.seconds(since: started), "simulation": simulated
        ]
        if let first = timing.firstByte { row["first_byte_at"] = first.utc }
        if let received = receipt.receivedAt { row["received_at"] = received }
        if let duration = receipt.responseMS { row["response_time_ms"] = duration }
        var line = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        line.append(0x0A)
        try append(line, to: raw)
        exchangeCount = receipt.id
        return receipt
    }

    func record(_ packet: [LiveReading], exchange: RecordedExchange?)
        throws -> (time: Double, event: HostInstant, source: String, power: Double?, mafFuel: Double?) {
        guard let csv else { throw CocoaError(.fileWriteUnknown) }
        // A local failure may occur before the write. Never reuse a previous
        // command's timestamp or attach uncorrelated sensor values to the CSV.
        if exchange?.source != (simulated ? "simulated" : "host_received") && packet.contains(where: { $0.status == "ok" }) {
            throw NSError(domain: "VAGLogger", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "У измерения нет подтверждённого времени приёма."
            ])
        }
        let event = exchange?.event ?? HostInstant.now()
        let time = event.seconds(since: started)
        let timestamp = exchange?.timestamp ?? event.utc
        let source = exchange?.source ?? "host_error"
        let timingFields = [exchange.map { String($0.id) } ?? "", source, exchange?.sentAt ?? "",
                            exchange?.receivedAt ?? "", exchange?.finishedAt ?? timestamp,
                            Self.number(exchange?.responseMS)] + (simulated ? ["true"] : [])
        let pids = Set(packet.map(\.pid))
        let anchor = Self.powerInputs.first(where: pids.contains)
        var updated = recent
        for row in packet where Self.powerInputs.contains(row.pid) {
            let key = row.pid == 0x24 ? 0x34 : row.pid
            updated[key] = Sample(time: time, value: Self.value(row))
        }
        let sample = anchor.map { _ in NativePowerEstimate(at: time, inputs: updated) }
        var text = ""
        for row in packet {
            let value = Self.value(row)
            let status = row.status == "ok" && value == nil ? "invalid_value" : row.status
            var fields = [timestamp, String(time), String(format: row.pid > 255 ? "%04X" : "%02X", row.pid),
                          row.name, value.map { String($0) } ?? "", row.unit, status]
            if let sample, row.pid == 0x10 {
                fields += [Self.number(sample.mafPower), sample.mafStatus,
                           Self.number(updated[0x34].map { time - $0.time })]
            } else {
                fields += ["", "", ""]
            }
            if let sample, row.pid == anchor {
                fields += [Self.number(sample.power), sample.source ?? "", sample.status,
                           Self.number(sample.ecuPower), sample.ecuStatus, Self.number(sample.mafFuelRate),
                           Self.number(sample.mafPower), sample.mafStatus]
            } else {
                fields += Array(repeating: "", count: 8)
            }
            fields += timingFields
            text += fields.map(Self.escapeCSV).joined(separator: ",") + "\r\n"
        }
        try append(Data(text.utf8), to: csv)
        recent = updated
        return (time, event, source, sample?.power, sample?.mafFuelRate)
    }

    private static func value(_ reading: LiveReading) -> Double? {
        guard reading.status == "ok", let value = reading.value, value.isFinite else { return nil }
        return value
    }

    private static func number(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "" }
        return String(value)
    }

    private static func escapeCSV(_ field: String) -> String {
        guard field.rangeOfCharacter(from: CharacterSet(charactersIn: ",\"\r\n")) != nil else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private func append(_ data: Data, to handle: FileHandle) throws {
        let start = try handle.offset()
        do {
            try handle.write(contentsOf: data)
        } catch {
            // A short write must not leave a partial RAW event or CSV packet.
            try? handle.truncate(atOffset: start)
            try? handle.seek(toOffset: start)
            throw error
        }
    }

    func close() {
        try? csv?.close()
        try? raw?.close()
        csv = nil
        raw = nil
    }
}
