import Foundation
import IOKit.pwr_mgt

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

private func checked(_ condition: Bool, _ text: String) throws {
    if !condition { throw Failure(text) }
}

/// Sleep assertions that macOS holds for this process right now.
private func sleepAssertions() -> Set<String> {
    var all: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess,
          let held = all?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
    return Set((held[NSNumber(value: getpid())] ?? []).compactMap { $0[kIOPMAssertionTypeKey] as? String })
}

@main
@MainActor
private struct SimulationChecks {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("motorgraph-sim-check-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        for vehicle in [TripVehicle.audiQ3, .escalade] {
            let session = LiveSession()
            var opened: URL?
            var observed: [String] = []
            session.onFolder = { opened = $0 }
            session.onReadings = { stamp, packet in observed += Array(repeating: stamp, count: packet.count) }
            session.start(atRest: true, vehicle: vehicle, simulated: true, duration: 0.6, root: root)
            await session.waitUntilFinished()
            try checked(session.phase == .finished && session.count > 0, "Session failed: \(session.message)")
            try checked(session.lastResponseMS != nil && session.affectedPackets == 0, "Missing response time or false errors")
            guard let folder = session.folder else { throw Failure("No recording") }
            try checked(opened == folder, "Wrong output folder notification")
            try checked(folder.lastPathComponent.hasPrefix("SIM_"), "Simulation not labelled")
            let metaData = try Data(contentsOf: folder.appendingPathComponent("meta.json"))
            let meta = try JSONSerialization.jsonObject(with: metaData) as? [String: Any]
            try checked(meta?["vehicle"] as? String == vehicle.rawValue && meta?["simulation"] as? Bool == true,
                        "Wrong vehicle or simulation metadata")
            try checked(meta?["obd_request_id"] as? String == (vehicle == .escalade ? "7DF" : "7E0"), "Address mismatch")
            let raw = try String(contentsOf: folder.appendingPathComponent("raw.jsonl"), encoding: .utf8).split(separator: "\n").map {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
            }
            try checked(raw.allSatisfy { $0["simulation"] as? Bool == true }, "Unmarked RAW")
            try checked(raw.contains { ($0["command"] as? String)?.contains(" ") == true }, "No learned count on wire")
            let file = folder.appendingPathComponent("measurements.csv")
            let csv = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\r\n").filter { !$0.isEmpty }
            let columns = csv[0].components(separatedBy: ",")
            try checked(observed.count == csv.count - 1, "CLI callback dropped readings")
            var wirePIDs = Set<String>()
            for (index, line) in csv.dropFirst().enumerated() {
                let fields = Dictionary(uniqueKeysWithValues: zip(columns, line.components(separatedBy: ",")))
                guard let id = fields["exchange_id"].flatMap(Int.init), (1...raw.count).contains(id) else { throw Failure("Lost receipt") }
                let receipt = raw[id - 1]
                try checked(fields["timestamp_utc"] == receipt["received_at"] as? String && fields["timestamp_source"] == "simulated"
                            && fields["timestamp_utc"] == observed[index] && fields["simulation"] == "true"
                            && fields["status"] == "ok", "CSV / RAW / CLI mismatch")
                wirePIDs.insert(fields["pid"]!)
            }
            let trip = try TripData.load(file)
            try checked(trip.rowCount == session.count && trip.peak?.value == session.dashboard.peak(.power)?.value,
                        "Peak or measurement count changed when reopened")
            try checked(trip.peak?.value != nil, "No power from the fixture")
            try checked(wirePIDs.contains(vehicle == .escalade ? "5E" : "34"), "Missing fuel or lambda")
            try checked(wirePIDs.contains(vehicle == .escalade ? "59" : "23"), "Missing rail pressure")

            let bench = SimulatedTransport(vehicle: vehicle)
            try await bench.connect()
            _ = try await bench.ask("ATSH7E0")
            var monitor = LiveMisfires(), counts: [Int] = []
            let cylinders = vehicle == .escalade ? [0, 0, 0, 0, 0, 1, 0, 3] : [0, 0, 1, 0]
            for _ in 0..<(6 + cylinders.count) {
                guard let command = monitor.nextCommand else { throw Failure("Truncated supported MIDs") }
                let payload = try LiveOBD.payload(LiveOBD.responseLines(await bench.ask(command)))
                let readings = monitor.consume(payload)
                if let value = readings.first?.value {
                    if vehicle == .escalade {
                        try checked(readings.count == 2 && readings[1].value == Double(counts.count),
                                    "Missing EWMA or cycle count overwritten")
                    } else { try checked(readings.count == 1, "Invented a historical counter") }
                    counts.append(Int(value))
                }
            }
            try checked(counts == cylinders, "Wrong per-cylinder Mode 06 counts")
            bench.close()
        }

        // Validate the full simulated engine mask separately from the real-world
        // mask: only the simulator is known to support the torque page so far.
        let all = SimulatedTransport(vehicle: .escalade)
        try await all.connect()
        var supported: Set<Int> = [], commands: [String] = [], readings: [Int: [Double]] = [:]
        struct Covered: Error {}
        do {
            try await LiveOBD.run(requireStationaryAtStart: true, onSupported: { supported = $0 }, ask: { cmd in
                commands.append(cmd)
                guard commands.count < 200 else { throw Failure("A background PID starved") }
                return try await all.ask(cmd)
            }) { packet in
                for row in packet where row.pid < 256 {
                    guard let value = row.value, row.status == "ok" else { throw Failure("Invalid \(row.name)") }
                    readings[row.pid, default: []].append(value)
                }
                if readings[0x32, default: []].count >= 2 { throw Covered() }
            }
        } catch is Covered {}
        all.close()
        let extra: [Int: Double] = [0x0A: 495, 0x14: 0.69, 0x18: 0.46, 0x19: 0.57,
                                    0x2F: 60, 0x32: -23.25, 0x3D: 496, 0x51: 1,
                                    0x61: 0, 0x62: 0, 0x63: 620]
        try checked(Set(readings.keys) == Set(supported.filter { $0 % 32 != 0 }), "Incomplete PID coverage")
        for (pid, expected) in extra {
            guard let actual = readings[pid]?.first else { throw Failure("Missing \(pid)") }
            try checked(abs(actual - expected) < 1e-8, "Unexpected value for \(pid)")
        }
        for pid in [0x13, 0x1C, 0x51, 0x63] {
            try checked(readings[pid]?.count == 1, "Repeated a static field \(pid)")
        }
        for cmd in ["0160", "011418", "011519", "013C3D", "016162"] {
            try checked(commands.contains(cmd), "Missing paired or optional request \(cmd)")
        }

        // Check the actual V8 rotation independently of the profile definitions.
        let rotations: [OBDProfile: [Int]] = [
            .thermostat: [0x0C, 0x05, 0x0F, 0x46, 0x0D, 0x04, 0x1F, 0x42, 0x10],
            .basic: [0x0C, 0x05, 0x0D, 0x0F, 0x42],
            .extended: [0x0C, 0x11, 0x49, 0x4C, 0x43, 0x33, 0x3C, 0x3D, 0x59, 0x44],
            .pressure: [0x0C, 0x59, 0x0A, 0x06, 0x07, 0x08, 0x09, 0x0B],
            .fuel: [0x0C, 0x05, 0x06, 0x07, 0x08, 0x09, 0x10, 0x5E, 0x03, 0x44,
                    0x0A, 0x14, 0x18, 0x15, 0x19, 0x2F, 0x32],
            .load: [0x0C, 0x04, 0x0B, 0x0F, 0x0E, 0x10, 0x61, 0x62, 0x63],
        ]
        for profile in OBDProfile.allCases where profile != .analysis {
            guard let expected = rotations[profile] else { throw Failure("Profile missing fixture") }
            let sequence = (profile == .thermostat ? [0x0D] : []) + expected + [expected[0]]
            let sim = SimulatedTransport(vehicle: .escalade)
            try await sim.connect()
            var mask = Set<Int>(), ids: [Int] = []
            struct Enough: Error {}
            do {
                try await LiveOBD.run(profile: profile, onSupported: { mask = $0 }, ask: sim.ask, onPacket: {
                    ids.append(contentsOf: $0.map(\.pid))
                    if ids.count == sequence.count { throw Enough() }
                })
                throw Failure("Profile did not poll anything")
            } catch is Enough {}
            sim.close()
            try checked(ids == sequence && Set(ids).isSubset(of: mask),
                        "Wrong \(profile.rawValue) rotation: \(ids)")
        }

        // Stop while a finished reply waits for the busy main thread. It is a cancellation, not a read error.
        let stopped = SimulatedTransport()
        try await stopped.connect()
        var asked = false
        let late = Task { asked = true; return try await stopped.ask("010C") }
        while !asked { await Task.yield() }
        usleep(50_000)
        late.cancel()
        stopped.close()
        do {
            _ = try await late.value
            throw Failure("A stopped request returned a reply")
        } catch is CancellationError {}

        // The timer is checked between requests. A long polling interval must
        // neither delay shutdown nor inject a timeout packet or an unfinished RAW line.
        let timed = LiveSession()
        timed.start(vehicle: .escalade, simulated: true, profile: .basic, duration: 0.1, interval: 3, root: root)
        await timed.waitUntilFinished()
        try checked(timed.phase == .finished && timed.count == 1, "Duration did not stop between requests")
        try checked(timed.vehicle == .escalade && timed.profile == .basic && timed.simulated,
                    "The dashboard lost the vehicle, profile or source of the finished recording")

        let manuallyStopped = LiveSession()
        manuallyStopped.start(simulated: true, root: root)
        while manuallyStopped.phase.busy && manuallyStopped.count == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let awake = sleepAssertions()
        try checked(awake.isSuperset(of: [kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertPreventUserIdleDisplaySleep]),
                    "The Mac may sleep while recording: \(awake)")
        manuallyStopped.stop()
        await manuallyStopped.waitUntilFinished()
        try checked(sleepAssertions().isEmpty, "The Mac is kept awake after the recording")
        try checked(manuallyStopped.phase == .finished && manuallyStopped.count > 0, "Manual stop lost recording")

        let invalid = LiveSession()
        invalid.start(simulated: true, duration: -.infinity, root: root)
        await invalid.waitUntilFinished()
        try checked(invalid.phase == .failed && invalid.folder == nil, "Invalid timing started a recording")

        print("Native simulated Audi/Cadillac: recorded values, timestamps, power replay, profiles, duration and cancellation passed.")
    }
}
