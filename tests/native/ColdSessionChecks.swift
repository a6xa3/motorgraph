import Foundation

@main @MainActor
private struct ColdSessionChecks {
    private struct Wire: Decodable {
        let command: String
        let received_at: String?
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("motorgraph-cold-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func commands(_ folder: URL) throws -> [String] {
            let raw = try String(contentsOf: folder.appendingPathComponent("raw.jsonl"), encoding: .utf8)
            return try raw.split(separator: "\n").map {
                let receipt = try JSONDecoder().decode(Wire.self, from: Data($0.utf8))
                precondition(receipt.received_at != nil)
                return receipt.command
            }
        }

        let session = LiveSession()
        var samples = 0
        session.onReadings = { [weak session] _, rows in
            if rows.first?.pid == 0x05 { samples += 1 }
            if samples == 40 { session?.stop() }
        }
        session.start(atRest: true, vehicle: .escalade, simulated: true, profile: .thermostat, duration: 12, root: root)
        await session.waitUntilFinished()
        precondition(session.phase == .finished && samples == 40, session.message)
        guard let folder = session.folder, let info = session.calibration else { preconditionFailure("Missing identification") }
        precondition(info.calids == ["SIM-E92-ENGINE", "SIM-E92-SYSTEM"])
        precondition(info.cvns == ["00112233", "AABBCCDD"] && info.errors.isEmpty && info.requestAddress == "7DF")
        let wire = try commands(folder)
        precondition(wire.filter { $0.hasPrefix("09") } == ["0900", "0904", "0906"])
        precondition(wire.firstIndex(of: "010D")! < wire.firstIndex(of: "0900")!)
        precondition(wire.firstIndex(of: "0906")! < wire.firstIndex(of: "ATS0")!)
        let csv = folder.appendingPathComponent("measurements.csv")
        let trip = try TripData.load(csv)
        precondition(TripEntry(file: csv).simulated && trip.profile == .thermostat && trip.calibration == info)
        precondition(trip.rowCount == session.count && trip.quality.invalidReadings == 0)
        precondition(trip.dashboard.defaultCharts(live: false, profile: trip.profile).first?.id == 0x05)
        let replay = ThermostatAnalysis(snapshot: trip.dashboard, vehicle: .escalade)
        let live = ThermostatAnalysis(snapshot: session.dashboard, vehicle: .escalade)
        precondition(replay.start == .ready && replay.running && replay.simulated && replay.rate == nil)
        precondition(replay.initialCoolant == -6 && replay.ambient == -7 && replay.intake == -7 && replay.peak == 94)
        precondition(replay.milestones.count == 5 && live.milestones == replay.milestones && replay.startTime == live.startTime)
        let data = try Data(contentsOf: folder.appendingPathComponent("thermostat.json"))
        let report = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(report["simulation"] as? Bool == true && report["peak_coolant_c"] as? Double == 94)
        precondition(report["milestones_s"] as? [String: Double] == replay.report["milestones_s"] as? [String: Double])

        // A fresh same-window session must have no access to the prior engine's identity.
        session.onReadings = { [weak session] _, _ in
            if (session?.count ?? 0) >= 8 { session?.stop() }
        }
        session.start(atRest: true, vehicle: .audiQ3, simulated: true, profile: .basic, duration: 3, root: root)
        precondition(session.calibration == nil)
        await session.waitUntilFinished()
        guard let other = session.folder, let noIDs = session.calibration else { preconditionFailure("Missing Mode 09 result") }
        let next = try commands(other)
        precondition(next.filter { $0.hasPrefix("09") } == ["0900", "0900"])
        precondition(next.contains("ATCRA7E8") && !next.contains("ATCRA") && next.contains("010C") && noIDs.errors["0900"] != nil)
        precondition(session.phase == .finished && noIDs.calids.isEmpty && noIDs.cvns.isEmpty)
        let reopened = try TripData.load(other.appendingPathComponent("measurements.csv"))
        precondition(reopened.profile == .basic && reopened.calibration == noIDs)
        precondition(!FileManager.default.fileExists(atPath: other.appendingPathComponent("thermostat.json").path))
        print("Cold profile, automatic engine identification, archive replay and session isolation passed.")
    }
}
