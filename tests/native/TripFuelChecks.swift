import Foundation

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw OBDIssue("FailedCheck: " + message) }
}

@main
enum TripFuelChecks {
    static func snapshot(_ rows: [(DashChannel, [(Double, Double?)])]) -> DashboardSnapshot {
        var data = DashboardSnapshot()
        for (channel, samples) in rows { for (time, value) in samples { data.append(Sample(time: time, value: value), to: channel) } }
        return data
    }

    static func line(_ range: ClosedRange<Int>, _ value: Double) -> [(Double, Double?)] { range.map { (Double($0), value) } }

    static func model() throws {
        // A V8 without a wideband sensor: 14.7 g/s of air at the ECU's own target of 1 is 1 g/s of petrol.
        var inputs = [0x0C: Sample(time: 1, value: 1500), 0x0D: Sample(time: 1, value: 60),
                      0x10: Sample(time: 1, value: 14.7), 0x44: Sample(time: 1, value: 1)]
        var model = NativePowerEstimate(at: 1, inputs: inputs)
        try check(model.source == "maf_commanded_lambda" && abs((model.mafFuelRate ?? 0) - 3600.0 / 745) < 1e-9,
                  "Commanded lambda: \(model)")
        inputs[0x44] = Sample(time: 0.7, value: 1)
        try check(NativePowerEstimate(at: 1, inputs: inputs).power == nil, "Commanded lambda from another moment")
        // A target like 0.24 can flash for a moment. An engine does not run on them.
        for target in [0.237, 0.593, 1.5] {
            inputs[0x44] = Sample(time: 1, value: target)
            try check(NativePowerEstimate(at: 1, inputs: inputs).mafFuelRate == nil, "Impossible commanded lambda \(target)")
        }
        // A car that has the sensor must not fall back when the sensor fails.
        inputs[0x44] = Sample(time: 1, value: 1)
        inputs[0x34] = Sample(time: 1, value: nil)
        model = NativePowerEstimate(at: 1, inputs: inputs)
        try check(model.status == "no_lambda" && model.mafFuelRate == nil, "Failed sensor replaced: \(model)")
        inputs[0x34] = Sample(time: 1, value: 2 / 1.5)
        try check(NativePowerEstimate(at: 1, inputs: inputs).source == "maf_lambda", "Measured lambda comes first")
    }

    static func totals() throws {
        // 100 s at 36 km/h is 1 km, at 7.2 l/h it takes 0.2 l.
        let cruise = TripFuel(snapshot([(.mafFuel, line(0...100, 7.2)), (.speed, line(0...100, 36))]))
        try check(abs((cruise?.litres ?? 0) - 0.2) < 1e-9 && abs((cruise?.kilometres ?? 0) - 1) < 1e-9
                  && abs((cruise?.per100 ?? 0) - 20) < 1e-9 && cruise?.idleLitres == 0, "Cruise: \(String(describing: cruise))")
        // Standing costs fuel and no distance. The car's own computer counts it too.
        let idle = TripFuel(snapshot([(.mafFuel, line(0...200, 7.2)), (.speed, line(0...100, 36) + line(101...200, 0))]))
        try check((idle?.per100 ?? 0) > 35 && abs((idle?.idleLitres ?? 0) - 0.2) < 0.005, "Idle: \(String(describing: idle))")
        // Neither fuel nor distance is invented for a gap, a failed reading or a stale speed.
        let gap = TripFuel(snapshot([(.mafFuel, line(0...100, 7.2) + line(1000...1100, 7.2)),
                                     (.speed, line(0...100, 36) + line(1000...1100, 36))]))
        try check(abs((gap?.litres ?? 0) - 0.4) < 1e-9 && abs((gap?.kilometres ?? 0) - 2) < 1e-9 && gap?.seconds == 200,
                  "Gap: \(String(describing: gap))")
        let failed = TripFuel(snapshot([(.mafFuel, [(0, 7.2), (1, nil), (2, nil), (3, nil), (4, 7.2), (5, 7.2)]), (.speed, line(0...5, 36))]))
        try check(failed?.seconds == 1, "Failed reading: \(String(describing: failed))")
        // Polled one by one, air arrives 0.3 s after lambda, so every cycle holds one empty estimate. It is not a pause.
        let blink = TripFuel(snapshot([(.mafFuel, (0...100).map { (Double($0), $0 % 4 == 2 ? nil : 7.2) }), (.speed, line(0...100, 36))]))
        try check(blink?.seconds == 100 && abs((blink?.litres ?? 0) - 0.2) < 1e-9, "Empty estimates: \(String(describing: blink))")
        let stale = TripFuel(snapshot([(.mafFuel, line(0...100, 7.2)), (.speed, line(0...10, 36))]))
        try check((stale?.seconds ?? 0) <= 20, "Stale speed: \(String(describing: stale))")
        // Speed can arrive as rarely as once in almost 10 seconds. Nothing of such a trip may be lost.
        let sparse = TripFuel(snapshot([(.mafFuel, line(0...96, 7.2)), (.speed, (0...10).map { (Double($0) * 9.6, 36) })]))
        try check(sparse?.seconds == 96 && abs((sparse?.kilometres ?? 0) - 0.96) < 1e-9, "Rare speed: \(String(describing: sparse))")
        // Too short for an average, but the litres are still real.
        let short = TripFuel(snapshot([(.mafFuel, line(0...10, 7.2)), (.speed, line(0...10, 36))]))
        try check(short != nil && short?.per100 == nil, "Short trip: \(String(describing: short))")
        // The ECU's own rate is better than any estimate.
        let direct = TripFuel(snapshot([(.mafFuel, line(0...100, 7.2)), (.fuelRate, line(0...100, 3.6)), (.speed, line(0...100, 36))]))
        try check(abs((direct?.litres ?? 0) - 0.1) < 1e-9, "Direct rate: \(String(describing: direct))")
        try check(TripFuel(snapshot([(.speed, line(0...100, 36))])) == nil && TripFuel(snapshot([(.mafFuel, line(0...100, 7.2))])) == nil,
                  "One channel is not enough")
    }

    static func archive() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("motorgraph-fuel-" + UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: file) }
        let header = "timestamp_utc,elapsed_s,pid,parameter,value,unit,status,power_status,power_estimate_ps,power_source,maf_fuel_lph"
        // What 0.10 saved on an Escalade: the estimate columns exist and are empty.
        var rows = [header]
        for second in 0...2 {
            rows += ["t\(second),\(second),0C,rpm,1500,rpm,ok,no_lambda,,,", "t\(second),\(second),0D,speed,60,km/h,ok,,,,",
                     "t\(second),\(second),10,maf,14.7,g/s,ok,,,,", "t\(second),\(second),44,commanded_equiv_ratio,1,ratio,ok,,,,"]
        }
        try rows.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let old = try TripData.load(file)
        try check(abs((old.dashboard.lastValid(.mafFuel, at: 1)?.value ?? 0) - 3600.0 / 745) < 1e-9
                  && (old.dashboard.lastValid(.power, at: 1)?.value ?? 0) > 0 && old.fuel?.seconds == 2,
                  "An older Escalade trip stays without fuel")
        try check(old.reconstructedPower, "Power computed now passes for recorded")
        // Without commanded lambda nothing may appear, not even an empty power card.
        try rows.filter { !$0.contains(",44,") }.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let none = try TripData.load(file)
        try check(none.dashboard.peak(.mafFuel) == nil && none.fuel == nil, "Fuel without lambda")

        let data = DashboardSnapshot()
        data.setSupportedMode01([0x0C, 0x0D, 0x10, 0x44])
        try check(data.defaultCharts(live: true, profile: .analysis).contains(.mafFuel), "Live card on a car with PID 44 only")
    }

    /// Optional: a real measurements.csv, given by path. Prints the totals for comparison with the dashboard.
    static func main() throws {
        try model()
        try totals()
        try archive()
        if let path = CommandLine.arguments.dropFirst().first {
            let trip = try TripData.load(URL(fileURLWithPath: path))
            print(trip.fuel.map { "\($0.litres) л, \($0.kilometres) км, \($0.per100 ?? 0) л/100 км, простой \($0.idleLitres) л, учтено \($0.seconds) с" } ?? "нет")
        }
        print("Fuel from commanded lambda, trip totals and older recordings passed.")
    }
}
