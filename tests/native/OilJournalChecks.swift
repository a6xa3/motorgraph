import Foundation
import SQLite3

@main
enum OilJournalChecks {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let audi = OilJournal(root: root, vehicle: .audiQ3, simulated: false)!
        let cadillac = OilJournal(root: root, vehicle: .escalade, simulated: false)!
        let simAudi = OilJournal(root: root, vehicle: .audiQ3, simulated: true)!
        let simCadillac = OilJournal(root: root, vehicle: .escalade, simulated: true)!
        precondition(OilJournal(root: root, vehicle: .unspecified, simulated: false) == nil)
        precondition(audi.file.lastPathComponent == "oil.sqlite3" && simAudi.file.lastPathComponent == "SIM_oil.sqlite3")
        precondition(Set([audi, cadillac, simAudi, simCadillac].map(\.file)).count == 4)
        let empty = try audi.history()
        precondition(empty.isEmpty && !FileManager.default.fileExists(atPath: audi.file.path))

        // The first journals had no schema version.
        var db: OpaquePointer?
        precondition(sqlite3_open(audi.file.path, &db) == SQLITE_OK)
        let fixture = """
            CREATE TABLE oil (id INTEGER PRIMARY KEY, km INTEGER, ml INTEGER,
                kind TEXT, level TEXT, recorded_utc TEXT DEFAULT CURRENT_TIMESTAMP);
            INSERT INTO oil VALUES(7,1000,0,'start','MAX','2026-01-02 12:34:56');
            INSERT INTO oil(km,ml,kind,level) VALUES(1400,150,'note','Уровень не измерен');
            """
        precondition(sqlite3_exec(db, fixture, nil, nil, nil) == SQLITE_OK && sqlite3_close(db) == SQLITE_OK)
        let legacy = try audi.history()
        precondition(legacy.map(\.id) == [7, 8] && legacy.first?.recordedUTC == "2026-01-02 12:34:56")
        precondition(OilSummary(legacy).reading?.km == 1000)
        _ = try audi.save(odometer: "2000", added: "100", event: .check, level: .maximum)
        let rows = try audi.save(odometer: "3000", added: "100", event: .check, level: .maximum)
        precondition(rows.count == 4 && rows.last?.recordedUTC != nil)
        let summary = OilSummary(rows)
        precondition(summary.reading?.km == 3000 && summary.intervals.map(\.litresPer1000KM) == [0.25, 0.1])
        precondition(summary.intervals.map(\.distanceKM) == [1000, 1000])

        let invalid: [(String, String, OilEvent, OilLevel)] = [
            ("2900", "0", .start, .maximum), ("3000", "0", .check, .maximum),
            ("3100", "0", .check, .between), ("3200", "0", .start, .minimum),
            ("3200", "20", .start, .maximum), ("3200", "0", .note, .unknown),
            ("3200", "-1", .note, .minimum), ("3200", "100000", .note, .minimum),
            ("+3200", "0", .note, .minimum), ("10000000", "0", .note, .minimum),
            ("٣٢٠٠", "0", .note, .minimum)
        ]
        for (km, ml, event, level) in invalid {
            do {
                _ = try audi.save(odometer: km, added: ml, event: event, level: level)
                preconditionFailure("Invalid observation accepted")
            } catch {}
        }
        let afterErrors = try audi.history()
        precondition(afterErrors.map(\.id) == rows.map(\.id))

        let simultaneousChecks = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<2 {
                group.addTask { (try? audi.save(odometer: "3100", added: "10", event: .check, level: .maximum)) != nil }
            }
            var successes = 0
            for await ok in group where ok { successes += 1 }
            return successes
        }
        precondition(simultaneousChecks == 1)
        let newSeries = try audi.save(odometer: "3200", added: "0", event: .start, level: .between)
        precondition(OilSummary(newSeries).intervals.isEmpty && OilSummary(newSeries).reading?.level == .between)

        do {
            _ = try cadillac.save(odometer: "3210", added: "100", event: .check, level: .between)
            preconditionFailure("Cadillac cannot use the Audi baseline")
        } catch {}
        let noCadillacRows = try cadillac.history()
        precondition(noCadillacRows.isEmpty)
        _ = try simAudi.save(odometer: "9000", added: "0", event: .start, level: .maximum)
        _ = try simCadillac.save(odometer: "10", added: "50", event: .note, level: .unknown)
        let finalAudi = try audi.history(), finalCadillac = try cadillac.history()
        precondition(finalAudi.count == 6 && finalCadillac.isEmpty)
        print("Oil journal SQLite compatibility, isolated vehicles/simulation, validation, rates and concurrent checks passed")
    }
}
