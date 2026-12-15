import Foundation

private struct FailedCheck: Error, CustomStringConvertible { let description: String }

@main
enum VehiclePreferencesChecks {
    private static func check(_ success: Bool, _ message: String) throws {
        if !success { throw FailedCheck(description: message) }
    }

    static func main() throws {
        let suite = "VehiclePreferencesChecks." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let audi = VehiclePreferences(vehicle: .audiQ3, defaults: defaults)
        let cadillac = VehiclePreferences(vehicle: .escalade, defaults: defaults)
        let generic = VehiclePreferences(vehicle: .unspecified, defaults: defaults)
        try check([audi, cadillac, generic].allSatisfy { $0.massKG == nil && $0.profile == nil },
                  "New vehicles must have no assumed mass or stored profile")
        audi.profile = .pressure
        audi.massKG = 1700.5
        cadillac.profile = .analysis
        cadillac.massKG = 2850
        generic.profile = .basic
        generic.massKG = 1400
        let reopened = VehiclePreferences(vehicle: .audiQ3, defaults: defaults)
        try check(reopened.profile == .pressure && reopened.massKG == 1700.5, "Audi preferences did not persist")
        for invalid in [0.0, -1, .nan, .infinity] { reopened.massKG = invalid }
        try check(audi.massKG == 1700.5, "An invalid mass overwrote a valid entry")
        try check(VehiclePreferences.parseMass("  1780,5 ") == 1780.5
                  && VehiclePreferences.parseMass("2900.5") == 2900.5, "Local decimal separator")
        for invalid in ["", "-1", "0", "nan", "Inf", "1.2,3", "12kg", "2e3", "2000,"] {
            try check(VehiclePreferences.parseMass(invalid) == nil, "Accepted mass \(invalid)")
        }
        audi.profile = nil
        audi.massKG = nil
        try check(reopened.profile == nil && reopened.massKG == nil
                  && cadillac.profile == .analysis && cadillac.massKG == 2850
                  && generic.profile == .basic && generic.massKG == 1400, "Cross-vehicle settings or clear")
        try history()
        print("Vehicle preferences and engine history checks passed.")
    }

    private static func history() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try check(try VehicleEngineCheck.history(root: root, vehicle: .audiQ3).isEmpty, "Absent recording folder")
        let metadata: [String: Any] = [
            "profile": "check_engine", "vehicle": "audi-q3", "vehicle_source": "manual", "simulation": false,
            "started_utc": "2026-01-02T03:04:05.001000Z"
        ]
        let complete: [String: Any] = [
            "mil": true, "stored": ["P0420"], "stored_count": 1, "pending": [], "permanent": [], "errors": [:]
        ]
        func fixture(_ name: String, meta: [String: Any] = [:], report: [String: Any]? = nil) throws {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let fields = metadata.merging(meta) { _, value in value }
            try JSONSerialization.data(withJSONObject: fields).write(to: folder.appendingPathComponent("meta.json"))
            try JSONSerialization.data(withJSONObject: report ?? complete)
                .write(to: folder.appendingPathComponent("check_engine.json"))
        }
        try fixture("full")
        try fixture("partial", meta: ["started_utc": "2026-01-02T03:04:05.002000Z"],
                    report: ["mil": false, "stored": [], "pending": ["P0303"], "errors": ["03": "NO DATA"]])
        try fixture("interrupted", meta: ["started_utc": "2026-01-02T03:04:06Z"],
                    report: ["stored": ["P0420"], "interrupted": "timeout"])
        try fixture("empty", meta: ["started_utc": "2026-01-01T10:00:00Z"], report: [:])
        try fixture("mismatch", meta: ["started_utc": "2026-01-01T09:00:00Z"],
                    report: ["mil": true, "stored": [], "stored_count": 1, "pending": [""], "permanent": []])
        try fixture("other", meta: ["vehicle": "escalade"], report: ["stored": ["P0172"]])
        try fixture("unknown", meta: ["vehicle": ""])
        try fixture("noVehicle", meta: ["vehicle": NSNull()])
        try fixture("nonDiagnostic", meta: ["profile": "analysis"])
        try fixture("badDate", meta: ["started_utc": "not a date"])
        try fixture("simulation", meta: ["simulation": true])
        try fixture("SIM_conflict")
        try fixture("simSource", meta: ["vehicle_source": "simulation"])
        try fixture("noSource", meta: ["simulation": NSNull()])
        try fixture("wrongReport", report: ["vehicle": "escalade", "stored": ["P0172"]])
        try fixture("simReport", report: ["simulation": true, "stored": ["P0172"]])
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"),
                                                  withDestinationURL: root.appendingPathComponent("full"))
        let checks = try VehicleEngineCheck.history(root: root, vehicle: .audiQ3)
        try check(checks.map { $0.id.lastPathComponent } == ["interrupted", "partial", "full", "empty", "mismatch"],
                  "Vehicles, simulations, unknown sources or dates mixed in history")
        try check(checks.map(\.status) == [.interrupted, .partial, .completed, .unknown, .partial],
                  "Distinguish interrupted, partial and completed sessions")
        try check(checks[0].stored == ["P0420"] && checks[0].pending == nil && checks[0].mil == nil
                  && checks[1].stored == nil && checks[1].pending == ["P0303"] && checks[1].mil == false,
                  "Preserve confirmed codes and unknown values across failures")
        try check(checks[2].mil == true && checks[2].pending == [] && checks[2].permanent == []
                  && checks[3].stored == nil && checks[4].stored == nil && checks[4].pending == nil,
                  "Missing or inconsistent lists treated as confirmed empty")
        let other = try VehicleEngineCheck.history(root: root, vehicle: .escalade)
        try check(other.count == 1 && other.first?.stored == ["P0172"], "Cadillac history isolation")
        try check(try VehicleEngineCheck.history(root: root, vehicle: .unspecified).isEmpty,
                  "Untagged checks were assigned to one vehicle")
    }
}
