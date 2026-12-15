private struct FailedCheck: Error, CustomStringConvertible { let description: String }

@main
enum TripCadenceChecks {
    private static func check(_ success: Bool, _ message: String) throws {
        if !success { throw FailedCheck(description: message) }
    }

    static func main() throws {
        var data = DashboardSnapshot()
        try check(TripCadence.report(data).isEmpty, "Empty recording")
        for channel in [DashChannel.power, .mafFuel] {
            data.append(Sample(time: 0, value: 1), to: channel)
            data.append(Sample(time: 1, value: nil), to: channel)
        }
        try check(TripCadence.report(data).isEmpty, "Derived values do not measure sensor cadence")

        let misfires = DashChannel.from(pid: 0x06A4)!
        let extra = DashChannel.from(pid: 0xABCD, name: "Archived", unit: "V")!
        data.append(Sample(time: 0, value: .nan), to: extra)
        data.append(Sample(time: 0, value: nil), to: misfires)
        data.append(Sample(time: 2, value: 0), to: misfires)
        for _ in 0..<3 { data.append(Sample(time: 0, value: 0), to: .speed) }
        let sparse = TripCadence.report(data)
        try check(sparse.map(\.channel) == [.speed, misfires, extra] && sparse.last?.channel.title == "Archived",
                  "Preserve measured channels, names and order")
        try check(sparse.map(\.validCount) == [3, 1, 0] && sparse.map(\.invalidCount) == [0, 1, 1],
                  "Valid zero, errors and non-finite readings")
        try check(sparse.allSatisfy {
            $0.frequencyHz == nil && $0.medianInterval == nil && $0.p95Interval == nil && $0.longestInterval == nil && $0.gapEnd == nil
        }, "Single, invalid and coincident samples must not infer a rate")

        // The wall clock jumps backwards. Only recorded elapsed time should matter.
        for t in [0, 1, 1, 2, 3, 7, 8, 13, 30] {
            data.notePacket(at: Double(t), utcMicroseconds: Int64(100 - t), source: "host_received")
            let value: Double? = [0, 3, 30].contains(t) ? nil : 0
            data.append(Sample(time: Double(t), value: value), to: .rpm)
        }
        let rpm = TripCadence.report(data)[0]
        try check(rpm.channel == .rpm && rpm.validCount == 6 && rpm.invalidCount == 3,
                  "Leading, interior and trailing errors stay on their own channel")
        try check(rpm.frequencyHz == 4.0 / 12, "Count only positive intervals over the observed span")
        try check(rpm.medianInterval == 3 && rpm.p95Interval == 5 && rpm.longestInterval == 5 && rpm.gapEnd == 7,
                  "Intervals 1, 5, 1, 5 bridge only interior failures and keep the first peak")

        var sample = DashboardSnapshot()
        var elapsed = 0.0
        sample.append(Sample(time: elapsed, value: 1), to: .maf)
        for interval in (1...20).reversed() {
            elapsed += Double(interval) / 8
            sample.append(Sample(time: elapsed, value: 1), to: .maf)
        }
        let even = TripCadence.report(sample)[0]
        try check(even.medianInterval == 10.5 / 8 && even.p95Interval == 19.0 / 8
                  && even.longestInterval == 2.5 && even.gapEnd == 2.5, "Exact P95 rank for twenty intervals")
        sample.append(Sample(time: elapsed + 10, value: 1), to: .maf)
        let odd = TripCadence.report(sample)[0]
        try check(odd.medianInterval == 11.0 / 8 && odd.p95Interval == 2.5 && odd.gapEnd == elapsed + 10,
                  "Odd median and nearest rank with an outlier")

        for i in 0...100_000 {
            sample.append(Sample(time: Double(i) / 8, value: i == 50_000 ? nil : 1), to: .rail)
        }
        let archive = TripCadence.report(sample)
        let rail = archive[0]
        try check(rail.validCount == 100_000 && rail.invalidCount == 1 && rail.medianInterval == 0.125
                  && rail.p95Interval == 0.125 && rail.longestInterval == 0.25 && rail.gapEnd == 50_001.0 / 8
                  && archive[1].medianInterval == odd.medianInterval, "Long recording and independent channel buffers")
        print("Trip cadence, failures, duplicate timestamps, quantiles and long recordings passed.")
    }
}
