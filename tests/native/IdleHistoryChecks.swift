import Foundation

@main
@MainActor
private enum IdleHistoryChecks {
    static func main() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("idle-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }

        func make(_ day: Int, trim: Double, vehicle: TripVehicle = .audiQ3, simulated: Bool = false,
                  speed: Int = 0, temp: Int = 95, missing: Bool = false) throws -> TripEntry {
            let folder = base.appendingPathComponent(String(day))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let meta: [String: Any] = ["vehicle": vehicle.rawValue, "simulation": simulated,
                                       "started_utc": String(format: "2026-01-%02dT10:00:00Z", day)]
            try JSONSerialization.data(withJSONObject: meta).write(to: folder.appendingPathComponent("meta.json"))
            var csv = "elapsed_s,pid,parameter,value,unit,status\n"
            for t in 0...12 {
                csv += "\(t),05,coolant,\(temp),C,ok\n\(t),0D,speed,\(speed),km/h,ok\n"
                csv += missing && t == 5 ? "5,0C,rpm,,rpm,error\n" : "\(t),0C,rpm,800,rpm,ok\n"
                csv += "\(t),07,ltft,\(trim),%,ok\n"
            }
            let file = folder.appendingPathComponent("measurements.csv")
            try csv.write(to: file, atomically: true, encoding: .utf8)
            return TripEntry(file: file)
        }

        let first = try make(1, trim: -1)
        let current = try make(9, trim: -9)
        let others = try [first, make(2, trim: -2), make(3, trim: -3), make(4, trim: -8),
                          make(5, trim: 50, vehicle: .escalade), make(6, trim: 60, simulated: true),
                          make(7, trim: 70, vehicle: .unspecified), make(8, trim: 80, speed: 5),
                          current, make(10, trim: -90)]
        let now = try TripData.load(current.file)
        let history = try IdleHistory.load(snapshot: now.dashboard, entry: current, entries: others)
        precondition(history.compared == 4 && history.changed.count == 1)
        let row = history.changed[0]
        precondition(row.channel == .ltft && row.current == -9 && row.previous == [-8,-3,-2,-1])
        precondition(row.typical == -2.5)
        for file in try [make(11, trim: 0, temp: 60), make(12, trim: 0, missing: true)] {
            let trip = try TripData.load(file.file)
            precondition(IdleHistory.summarize(trip.dashboard).isEmpty)
        }
        let unmarked = try IdleHistory.load(snapshot: now.dashboard, entry: others[6], entries: others)
        let simulated = try IdleHistory.load(snapshot: now.dashboard, entry: others[5], entries: others)
        precondition(unmarked.compared == 0 && simulated.compared == 0)
        precondition(!IdleHistory.Row(channel: .ltft, current: 13, previous: [2,0,0,1]).repeatedShift)
        precondition(!IdleHistory.Row(channel: .rail, current: 41, previous: [41,39,39,39]).repeatedShift)
        precondition(IdleHistory.Row(channel: .maf, current: 4, previous: [4,3.2,3.2,3]).repeatedShift)

        let recording = try LiveRecording(root: base, vehicle: .audiQ3, massKG: 1825.5)
        try recording.setSupportedMode01([0x0C])
        recording.close()
        let meta = try Data(contentsOf: recording.folder.appendingPathComponent("meta.json"))
        let info = try JSONSerialization.jsonObject(with: meta) as! [String: Any]
        precondition(info["vehicle_mass_kg"] as? Double == 1825.5)
        let options = try MotorgraphOptions.parse(["gui", "--vehicle", "escalade", "--profile", "pressure"])
        var selected = TripVehicle.audiQ3
        let tools = AdapterPanelModel(options: options)
        tools.applyInitial(to: LiveSession(), vehicle: &selected)
        tools.selectVehicle(selected)
        precondition(selected == .escalade && tools.profile == .pressure)
        print("Idle windows, repeated shifts, vehicle separation, history cutoff, saved mass and explicit profile passed")
    }
}
