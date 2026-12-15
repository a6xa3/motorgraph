import Foundation

@main
enum ComparisonChecks {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let header = "elapsed_s,pid,parameter,value,unit,status,timestamp_source"
        func entry(_ name: String, _ rows: [String]) throws -> TripEntry {
            let url = root.appendingPathComponent(name + ".csv")
            try ([header] + rows).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return TripEntry(file: url)
        }
        let first = try entry("measurements", [
            "0,0C,rpm,0,rpm,ok,host_received", "0,23,rail,15000,kPa,ok,host_received",
            "0,ABCD,external,2,V,ok,host_received", "0,10,maf,,g/s,error,host_finished",
            "0.5,0C,rpm,1000,rpm,ok,host_received", "1,0C,rpm,,rpm,timeout,host_finished",
            "1.5,0C,rpm,1200,rpm,ok,host_received", "12,0C,rpm,800,rpm,ok,host_received"
        ])
        let second = try entry("other", [
            "0.2,0C,rpm,1100,rpm,ok,host_received", "0.2,59,rail,16000,kPa,ok,host_received",
            "0.2,ABCD,external,3,mV,ok,host_received", "0.2,10,maf,2,g/s,ok,host_received",
            "0.7,0C,rpm,2000,rpm,ok,host_received"
        ])
        let simulation = try entry("simulation", ["0,0C,rpm,1000,rpm,ok,simulated"])
        let choices = TripComparison.candidates([first, second, simulation], excluding: first, simulated: false)
        precondition(choices.map(\.file) == [second.file])
        let a = try TripData.load(first.file)
        let b = try TripComparison.load(second, excluding: first.file)
        precondition(b.analysis == nil && b.cadence.isEmpty)
        let sim = try TripData.load(simulation.file)
        precondition(TripComparison.common(a, sim).isEmpty)
        precondition(TripComparison.common(a, b) == [.rpm], "Mixed pressure PIDs, unknown units or failed reads")
        let sameFile = root.appendingPathComponent("alias.csv")
        try FileManager.default.createSymbolicLink(at: sameFile, withDestinationURL: first.file)
        precondition((try? TripComparison.load(TripEntry(file: sameFile), excluding: first.file)) == nil)
        let sidecar = root.appendingPathComponent("afm.csv")
        try "timestamp_utc,elapsed_s,mode,source\n".write(to: sidecar, atomically: true, encoding: .utf8)
        precondition((try? TripComparison.load(TripEntry(file: sidecar), excluding: first.file)) == nil)

        let graph = TripComparison(a.dashboard.series[.rpm]!, b.dashboard.series[.rpm]!, channel: .rpm)!
        precondition(graph.low == 0 && graph.high == 2000)
        precondition(graph.overlap(offset: 1) == 1.2...1.7)
        precondition(graph.overlap(offset: -0.5) == 0...(0.7 - 0.5))
        precondition(graph.overlap(offset: 12) == nil && graph.overlap(offset: -1) == nil)
        precondition(graph.a.points.map(\.run) == [1, 1, 2, 3], "Error or late point bridged a gap")
        precondition(TripComparison.reading(a, .rpm, at: 0)?.value == 0)
        precondition(TripComparison.reading(a, .rpm, at: 1) == nil)
        precondition(TripComparison.reading(a, .rpm, at: 4) == nil)
        precondition(TripComparison.reading(b, .rpm, at: 0.3 - 0.1)?.value == 1100)
        precondition(TripComparison.reading(b, .rpm, at: 1.2 - 0.5)?.value == 2000)
        precondition(TripComparison.reading(b, .rpm, at: 0.1) == nil)
        precondition(TripComparison.reading(b, .rpm, at: 0.8) == nil)

        var rows = [Sample]()
        for i in 0..<120_000 {
            let value: Double? = i == 22 ? nil : (i == 21 ? 9000 : (i == 23 ? -42 : 50))
            rows.append(Sample(time: Double(i) * 0.1, value: value))
        }
        let trace = TripComparison.Trace(rows, channel: .rpm)!
        precondition(trace.points.count <= 4 * 1601 && trace.low == -42 && trace.high == 9000)
        precondition(trace.points.prefix(4).map(\.index) == [0, 21, 23, 74])
        precondition(trace.points[1].run != trace.points[2].run, "Gap inside the same display bin was lost")
        print("Trip comparison passed · 120000 rows → \(trace.points.count) plotted points, full-resolution cursor")
    }
}
