import Foundation

@main
struct AFMJournalChecks {
    struct ExpectedFailure: Error {}
    static func rejects(_ work: () throws -> Void) throws {
        do { try work() } catch { return }
        throw ExpectedFailure()
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let stamp = "2026-12-12T01:02:03.123456Z"
        func event(_ time: Double, _ mode: AFMMode, _ source: AFMSource, utc: String? = nil) -> AFMEvent {
            AFMEvent(time: time, utc: utc ?? stamp, mode: mode, source: source)
        }
        let missing = try AFMJournal.load(folder: root)
        precondition(missing.events.isEmpty && !fm.fileExists(atPath: root.appendingPathComponent("afm.csv").path))
        let meta = root.appendingPathComponent("meta.json")
        try Data(#"{"simulation":false}"#.utf8).write(to: meta)
        try rejects { _ = try AFMJournal(folder: root, simulated: true) }
        let writer = try AFMJournal(folder: root, simulated: false)
        try rejects { _ = try AFMJournal(folder: root, simulated: false) }
        let first = event(0, .unknown, .cluster)
        let next = event(1, .v4, .cluster)
        let earlier = event(0.75, .v8, .cluster)
        let repeated = event(0.9, .v8, .cluster)
        let sameTime = event(1, .unknown, .cluster)
        let manual = event(2, .v4, .cluster, utc: "2026-12-12T01:02:02.123456Z")
        for sample in [first, next, earlier, repeated, sameTime, manual] { try writer.append(sample) }
        for bad in [event(.nan, .unknown, .cluster), event(-1, .v8, .cluster), event(.infinity, .v8, .cluster),
                    event(2, .v8, .simulation), event(2, .v8, .ecu), event(3, .v8, .cluster, utc: "2026-02-31T01:02:03.123456Z"),
                    event(3, .v8, .cluster, utc: "oops,override\n")] {
            try rejects { try writer.append(bad) }
        }
        writer.close()
        writer.close()
        try rejects { try writer.append(next) }
        let timeline = try AFMJournal.load(folder: root)
        precondition(timeline.events == [first, earlier, repeated, next, sameTime, manual])
        precondition(timeline.last(at: -1) == nil && timeline.last(at: .nan) == nil)
        precondition(timeline.last(at: 0.1) == first && timeline.last(at: 0.8) == earlier)
        precondition(timeline.last(at: 1) == sameTime && timeline.last(at: 3) == manual)
        var imported = timeline
        let factory = event(0.8, .v4, .ecu, utc: "")
        imported.append(factory)
        precondition(imported.last(at: 0.8) == factory)

        let url = root.appendingPathComponent("afm.csv")
        var saved = try Data(contentsOf: url)
        saved.append(Data("2026-12-12T01:02".utf8))
        try saved.write(to: url)
        let partial = try AFMJournal.load(folder: root)
        precondition(partial.events == timeline.events)
        saved.append(10)
        try saved.write(to: url)
        try rejects { _ = try AFMJournal.load(folder: root) }

        let other = root.appendingPathComponent("SIM_1")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        let sim = try AFMJournal(folder: other, simulated: true)
        try rejects { try sim.append(manual) }
        let simEvent = event(1.25, .v4, .simulation)
        try sim.append(simEvent)
        sim.close()
        let simulated = try AFMJournal.load(folder: other)
        precondition(simulated.events == [simEvent])
        try Data(#"{"simulation":false}"#.utf8).write(to: other.appendingPathComponent("meta.json"))
        try rejects { _ = try AFMJournal.load(folder: other) }
        print("AFM journal passed: provenance, unknown states, cursor order, clock corrections, incomplete writes and old archives.")
    }
}
