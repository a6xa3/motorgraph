import Foundation

@MainActor
@main
private struct AFMSessionChecks {
    struct WireRow: Decodable {
        let command: String
        let received_at: String?
        let simulation: Bool
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("motorgraph-afm-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        for vehicle in [TripVehicle.escalade, .audiQ3] {
            let session = LiveSession()
            session.onReadings = { [weak session] _, _ in
                guard let session else { return }
                // Synthetic mode changes with the simulated engine; end on actual events.
                if vehicle == .escalade ? (session.afm?.events.count ?? 0) >= 3 : session.count >= 5 {
                    session.stop()
                }
            }
            session.start(atRest: true, vehicle: vehicle, simulated: true, profile: .basic, duration: 12, root: root)
            await session.waitUntilFinished()
            precondition(session.phase == .finished && session.afmError == nil && session.count > 0, session.message)
            guard let folder = session.folder else { preconditionFailure("Missing simulated session") }
            let sidecar = folder.appendingPathComponent("afm.csv")
            let csv = folder.appendingPathComponent("measurements.csv")
            let archive = try TripData.load(csv)
            let raw = try String(contentsOf: folder.appendingPathComponent("raw.jsonl"), encoding: .utf8)
            let rows = try raw.split(separator: "\n").map { try JSONDecoder().decode(WireRow.self, from: Data($0.utf8)) }
            let allowed = Set(["ATI", "ATWS", "ATE0", "ATL0", "ATS0", "ATS1", "ATH1", "ATSP6", "ATCAF1",
                               "ATSH7DF", "ATSH7E0", "ATCRA7E8", "0100", "0120", "0140",
                               "0900", "0904", "0906",
                               "010C", "0105", "010D", "010F", "0142"])
            precondition(!rows.isEmpty && rows.allSatisfy {
                guard let request = $0.command.split(separator: " ").first else { return false }
                return $0.simulation && allowed.contains(String(request))
            }, "AFM added a command outside basic telemetry")
            precondition(session.count == archive.rowCount && !session.canMarkAFM)
            if vehicle == .audiQ3 {
                precondition(archive.afm == nil && session.afm == nil && !FileManager.default.fileExists(atPath: sidecar.path))
                continue
            }
            let journal = try AFMJournal.load(folder: folder)
            let stamps = Set(rows.compactMap(\.received_at))
            precondition(journal.events.map(\.mode) == [.v8, .v4, .v8])
            precondition(journal.events.allSatisfy { $0.source == .simulation && stamps.contains($0.utc) })
            precondition(archive.afmSimulated && archive.afmError == nil && !archive.externalAFM)
            precondition(archive.afm?.events == journal.events && journal.events == session.afm?.events)
            precondition(archive.duration == session.elapsed)
            let openedSidecar = try TripData.load(sidecar)
            precondition(openedSidecar.rowCount == archive.rowCount && openedSidecar.afm?.events == journal.events)
        }

        // A passenger can make an observation between the last ECU packet and Stop.
        let origin = HostInstant.now()
        let writer = try LiveRecording(root: root, started: origin, vehicle: .escalade)
        let journal = try AFMJournal(folder: writer.folder, simulated: false)
        let timing = OBDExchangeTime(sent: origin, firstByte: origin, received: origin, finished: origin)
        let received = try writer.exchange("010C", "7E8 04 41 0C 0B E0\r>", nil, timing: timing)
        let reading = LiveReading(pid: 0x0C, name: "rpm", unit: "rpm", value: 760, status: "ok")
        _ = try writer.record([reading], exchange: received)
        let observedAt = HostInstant(unixMicroseconds: origin.unixMicroseconds + 2_500_000,
                                     monotonicNanoseconds: origin.monotonicNanoseconds + 2_500_000_000)
        let late = AFMEvent(time: observedAt.seconds(since: origin), utc: observedAt.utc, mode: .v4, source: .cluster)
        try journal.append(late)
        writer.close()
        journal.close()
        let archive = try TripData.load(writer.folder.appendingPathComponent("measurements.csv"))
        precondition(archive.duration == late.time && archive.rowCount == 1 && !archive.afmSimulated && archive.afmError == nil)
        precondition(archive.afm?.last(at: 2.49) == nil && archive.afm?.last(at: archive.duration) == late)
        print("AFM end-to-end: Escalade simulation, normal OBD traffic, Audi isolation and final manual observation passed.")
    }
}
