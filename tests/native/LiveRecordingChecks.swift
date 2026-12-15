import Foundation

private struct CheckFailure: Error { let reason: String }

@main
enum LiveRecordingChecks {
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw CheckFailure(reason: message) }
    }

    private static func powerChecks() throws {
        // Invented values: the first air reading is 600 ms older than lambda, the second 120 ms newer.
        var inputs = [
            0x0C: Sample(time: 10.48, value: 6000),
            0x10: Sample(time: 10, value: 180),
            0x34: Sample(time: 10.6, value: 0.8)
        ]
        var model = NativePowerEstimate(at: 10.6, inputs: inputs)
        try check(model.status == "unsynced_maf_lambda" && model.power == nil, "Rejected asynchronous peak")
        inputs[0x10] = Sample(time: 10.72, value: 150)
        model = NativePowerEstimate(at: 10.72, inputs: inputs)
        try check(model.source == "maf_lambda" && abs((model.power ?? 0) - 223.713) < 0.001,
                  "Reproduced aligned estimate")
        inputs[0x5E] = Sample(time: 10.72, value: 12.5)
        model = NativePowerEstimate(at: 10.72, inputs: inputs)
        try check(model.source == "fuel_rate" && abs((model.power ?? 0) - 45.370) < 0.001, "Direct fuel priority")
        inputs[0x5E] = Sample(time: 10.72, value: 0)
        model = NativePowerEstimate(at: 10.72, inputs: inputs)
        try check(model.status == "zero_fuel_rate" && model.power == nil && model.ecuPower == 0, "Fuel cut")
        inputs[0x0C] = Sample(time: 10.72, value: 0)
        try check(NativePowerEstimate(at: 10.72, inputs: inputs).status == "engine_off", "Ignition only")
        inputs[0x0C] = Sample(time: 10.72, value: 750)
        inputs[0x5E] = nil
        try check(NativePowerEstimate(at: 10.72, inputs: inputs).status == "low_rpm_context", "Missing speed")
        inputs[0x0D] = Sample(time: 10.72, value: 0)
        try check(NativePowerEstimate(at: 10.72, inputs: inputs).status == "idle", "Parked idle")
        model = NativePowerEstimate(at: 11.721, inputs: inputs)
        try check(model.status == "no_rpm" && model.mafStatus == "stale_maf", "Stale inputs")
        inputs = [0x0C: Sample(time: 1, value: 2500), 0x10: Sample(time: 0.75, value: 50),
                  0x34: Sample(time: 1, value: 1)]
        try check(NativePowerEstimate(at: 1, inputs: inputs).status == "ok", "Inclusive skew bound")
        inputs[0x10] = Sample(time: 0.749, value: 50)
        try check(NativePowerEstimate(at: 1, inputs: inputs).status == "unsynced_maf_lambda", "Skew bound")
        inputs[0x10] = Sample(time: 1, value: 655.35)
        try check(NativePowerEstimate(at: 1, inputs: inputs).status == "maf_limit", "Saturated MAF")
        inputs[0x10] = Sample(time: 1, value: 50)
        inputs[0x34] = Sample(time: 1, value: 1.99)
        try check(NativePowerEstimate(at: 1, inputs: inputs).status == "lambda_limit", "Saturated lambda")
    }

    @MainActor
    static func main() throws {
        try powerChecks()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = HostInstant(unixMicroseconds: 1_700_000_000_000_000, monotonicNanoseconds: 1_000_000)
        func instant(_ nanos: UInt64, adjustmentUS: Int64 = 0) -> HostInstant {
            HostInstant(unixMicroseconds: origin.unixMicroseconds + Int64(nanos / 1000) + adjustmentUS,
                        monotonicNanoseconds: origin.monotonicNanoseconds + nanos)
        }
        let writer = try LiveRecording(root: root, started: origin, vehicle: .escalade)
        let id = UUID()
        try writer.setDevice(id)
        try writer.setEngineAddress("7DF")
        let actual = "7E8 10 0F 41 10 13 88 24 80\r7E8 21 00 00 00 0C 2E E0 23\r7E8 22 05 DC 00 00 00 00 00\r\r>"
        // Inject a delayed ACK and a wall clock correction. The prompt determines
        // the packet's UTC; round trip and ordering use monotonic ticks.
        let first = OBDExchangeTime(sent: instant(5_000_000), firstByte: instant(22_116_000),
                                    received: instant(25_123_456, adjustmentUS: -500_000),
                                    finished: instant(325_123_456, adjustmentUS: -500_000))
        let run = try writer.exchange("0110240C23 3", actual, nil, timing: first)
        try check(run.belongs(to: "0110240C23") && !run.belongs(to: "010C"), "Hinted wire correlation")

        func measurement(_ pid: Int, _ name: String, _ unit: String, _ value: Double?, _ status: String = "ok") -> LiveReading {
            LiveReading(pid: pid, name: name, unit: unit, value: value, status: status)
        }
        let running = try writer.record([measurement(0x10, "maf", "g/s", 50),
                                         measurement(0x24, "oxygen", "ratio", 1),
                                         measurement(0x0C, "rpm", "rpm", 3000),
                                         measurement(0x23, "rail_pressure", "kPa", 15000)], exchange: run)
        let second = OBDExchangeTime(sent: instant(330_000_000), firstByte: instant(345_000_000),
                                     received: instant(345_000_000), finished: instant(345_010_000))
        let stop = try writer.exchange("010C5E", "7E8 07 41 0C 00 00 5E 00 0F\r>", nil, timing: second)
        let stopped = try writer.record([measurement(0x0C, "rpm", "rpm", 0),
                                         measurement(0x5E, "engine_fuel_rate", "L/h", 0.75)], exchange: stop)
        let incomplete = OBDExchangeTime(sent: instant(350_000_000), firstByte: instant(360_000_000),
                                         received: nil, finished: instant(500_000_000))
        let timeout = try writer.exchange("010C", "7E8 04 41", "timeout", timing: incomplete)
        _ = try writer.record([measurement(0x0C, "rpm", "rpm", nil, "timeout, \"ELM\"\npartial")], exchange: timeout)
        do {
            _ = try writer.record([measurement(0x0C, "rpm", "rpm", 3000)], exchange: nil)
            throw CheckFailure(reason: "Accepted a sensor value without an exchange")
        } catch let error as NSError where error.domain == "VAGLogger" {}
        writer.close()
        writer.close()
        do {
            _ = try writer.record([], exchange: nil)
            throw CheckFailure(reason: "Closed recording accepted a packet")
        } catch is CocoaError {}

        let csvFile = writer.folder.appendingPathComponent("measurements.csv")
        let trip = try TripData.load(csvFile)
        try check(!trip.reconstructedPower && trip.rowCount == 7, "Round-trip packet count and quoted multiline status")
        try check(abs((running.power ?? 0) - 59.657) < 0.001 && trip.peak?.value == running.power && running.time == trip.peak?.time,
                  "Live and saved powers and timestamps agree")
        try check(stopped.power == nil && trip.reading(.power, at: stopped.time) == nil, "No synthetic idle power")
        try check(trip.reading(.rail, at: running.time) == 150, "Standard kPa archive unit")
        let text = try String(contentsOf: csvFile, encoding: .utf8)
        let rows = text.components(separatedBy: "\r\n")
        let header = rows[0].components(separatedBy: ",")
        try check(header.count == 24 && Set(header).count == 24, "CSV schema")
        func field(_ column: String, row: Int) -> String? {
            guard let index = header.firstIndex(of: column) else { return nil }
            return rows[row].components(separatedBy: ",")[index]
        }
        try check(field("power_source", row: 1) == "maf_lambda" && field("power_status", row: 1) == "ok"
                  && field("measured_lambda_age_s", row: 1).flatMap(Double.init) == 0
                  && field("ecu_fuel_status", row: 1) == "no_fuel_rate", "Grouped snapshot anchored on MAF")
        try check(field("power_status", row: 2) == "" && field("power_estimate_ps", row: 3) == ""
                  && field("timestamp_utc", row: 1) == field("timestamp_utc", row: 4), "One timestamp and estimate per packet")
        try check(field("power_status", row: 6) == "engine_off" && field("power_from_ecu_fuel_ps", row: 6) != "",
                  "Independent fuel model and suppressed summary")

        let metaData = try Data(contentsOf: writer.folder.appendingPathComponent("meta.json"))
        let meta = try JSONSerialization.jsonObject(with: metaData) as? [String: Any]
        try check(meta?["simulation"] as? Bool == false && meta?["profile"] as? String == "live"
                  && meta?["device"] as? String == id.uuidString
                  && meta?["vehicle"] as? String == "escalade" && meta?["vehicle_source"] as? String == "manual"
                  && meta?["obd_request_id"] as? String == "7DF" && meta?["obd_response_id"] as? String == "7E8",
                  "Native live metadata")
        let raw = try String(contentsOf: writer.folder.appendingPathComponent("raw.jsonl"), encoding: .utf8)
        let records = try raw.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        try check(records.count == 3 && records[0]["response"] as? String == actual
                  && records[0]["error"] is NSNull && records[0]["first_byte_at"] as? String == first.firstByte?.utc,
                  "RAW bytes and first notification")
        for row in 1...4 {
            try check(field("exchange_id", row: row) == "1" && records[0]["exchange_id"] as? Int == 1
                      && field("timestamp_utc", row: row) == first.received?.utc
                      && field("timestamp_utc", row: row) == records[0]["received_at"] as? String
                      && field("finished_at", row: row) == first.finished.utc
                      && field("timestamp_source", row: row) == "host_received", "Every grouped row uses the prompt timestamp")
        }
        try check(abs(running.time - 0.025123456) < 1e-12 && abs((run.responseMS ?? 0) - 20.123456) < 1e-9,
                  "Monotonic sub-millisecond accuracy across a backward UTC step")
        try check(records[2]["response"] as? String == "7E8 04 41" && records[2]["received_at"] == nil
                  && records[2]["response_time_ms"] == nil && records[2]["finished_at"] as? String == incomplete.finished.utc,
                  "A partial response has a finish timestamp only")
        let errorFields = Array(rows[7].components(separatedBy: ",").suffix(6))
        try check(errorFields == ["3", "host_finished", incomplete.sent.utc, "", incomplete.finished.utc, ""],
                  "An error cannot inherit an earlier response")
        print("Native recording checks passed")
    }
}
