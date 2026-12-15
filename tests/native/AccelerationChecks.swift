private struct FailedCheck: Error, CustomStringConvertible { let description: String }

@main
enum AccelerationChecks {
    private typealias Rows = [(Double, Double?)]
    private static let ramp: Rows = [(1, 36), (2, 48), (3, 60), (4, 72)]

    private static func check(_ success: Bool, _ message: String) throws {
        if !success { throw FailedCheck(description: message) }
    }

    private static func near(_ value: Double?, _ expected: Double) -> Bool {
        guard let value else { return false }
        return abs(value - expected) < 1e-9
    }

    private static func runs(_ speed: Rows, power: Rows = []) -> [AccelerationAnalysis.Run] {
        var snapshot = DashboardSnapshot()
        for (t, v) in speed { snapshot.append(Sample(time: t, value: v), to: .speed) }
        for (t, v) in power { snapshot.append(Sample(time: t, value: v), to: .power) }
        return AccelerationAnalysis(snapshot: snapshot).runs
    }

    static func main() throws {
        // 10 to 20 m/s in 3 s adds 150 kJ per tonne, i.e. 50 kW/t.
        let moving = runs([(0, 0), (0.75, 0)] + ramp + [(5, 65)])
        try check(moving.count == 1, "Missing measured run")
        let run = moving[0]
        try check(run.start == 1 && run.end == 4 && run.duration == 3 && run.sampleCount == 4
                  && run.startKMH == 36 && run.endKMH == 72 && [2, 3].contains(run.focus),
                  "Use only measured speeds and focus a real interior sample")
        try check(near(run.kineticPSPerTonne, 50 / 0.73549875) && near(run.kineticPS(massKG: 1800), 90 / 0.73549875)
                  && run.fuelMeanPS == nil, "Velocity units, kinetic energy, metric horsepower and mass")
        for mass: Double? in [nil, 0, -1, .nan, .infinity] {
            try check(run.kineticPS(massKG: mass) == nil, "Never invent a vehicle mass")
        }

        let edge: Rows = [(1.2, 5), (1.45, 10), (3.95, 15), (4.2, 20)]
        try check(runs(edge).count == 1, "Inclusive 3 s duration, 2.5 s gap and 15 km/h gain")
        let rejected: [Rows] = [
            [], [(0, 0), (1, 10), (2, 20), (3, 30)], [(0, 10), (2, 30), (4, 50)],
            [(0, 5), (1, 10), (2, 15), (3, 19.99)], [(0, 5), (1, 10), (2, 15), (2.999, 20)],
            [(0, 5), (1, 10), (3.501, 15), (4, 20)], [(0, 5), (1, 10), (1, 15), (4, 20)],
            [(0, 10), (1, 20), (2, 20), (3, 30), (4, 40)],
            [(0, 10), (1, 20), (2, 18), (3, 30), (4, 40)],
            [(0, 10), (1, 20), (2, 30), (3, 190)]
        ]
        for (index, points) in rejected.enumerated() {
            try check(runs(points).isEmpty, "Short, interrupted or implausible acceleration \(index)")
        }
        for invalid: Double? in [nil, 0, -1, 256, .nan] {
            try check(runs([(0, 10), (1, 15), (2, invalid), (3, 25), (4, 35)]).isEmpty,
                      "Do not bridge invalid speed readings")
        }

        // Clip at 1 and 4 s. The five contributing trapezoids have areas
        // 7.5, 10, 45, 40 and 7.5 PS·s despite the irregular sampling cadence.
        let varying: Rows = [(0, 999), (0.5, 0), (1.5, 20), (1.75, 60), (2.5, 60), (3.5, 20), (4.5, 0), (5, 999)]
        try check(near(runs(ramp, power: varying).first?.fuelMeanPS, 110.0 / 3),
                  "Time-weighted mean over the measured interval, independent of peaks outside it")
        let missing: [Rows] = [
            [(1.01, 1), (2, 2), (3, 3), (4, 4)], [(1, 1), (2, 2), (3, 3), (3.99, 4)],
            [(1, 1), (2, 2), (3.001, 3), (4, 4)], [(1, 1), (2, 2), (2.2, nil), (3, 3), (4, 4)],
            [(1, 1), (2, -1), (3, 3), (4, 4)], [(1, 1), (2, 2), (2, 4), (3, 3), (4, 4)]
        ]
        for points in missing {
            let result = runs(ramp, power: points)
            try check(result.count == 1 && result[0].fuelMeanPS == nil,
                      "Incomplete fuel coverage must not discard the speed interval or invent power")
        }
        let zero: Rows = [(1, 0), (2, 0), (3, 0), (4, 0)]
        try check(runs(ramp, power: zero).first?.fuelMeanPS == 0, "A genuine zero differs from missing data")
        let speed = ramp + [(5, 0), (6, 10), (7, 15), (8, 20), (9, 25), (10, 0),
                            (11, 10), (12, 20), (13, 30), (14, 40)]
        let power: Rows = [(1, 100), (2, nil), (6, 80), (7, 80), (8, 80), (9, 80),
                           (11, 50), (12, 50), (13, 50), (14, 50)]
        let ordered = runs(speed, power: power)
        try check(ordered.map(\.start) == [11, 6, 1] && ordered.map(\.fuelMeanPS) == [50, 80, nil],
                  "Prefer comparable runs, then measured gain, with independent power windows")
        print("Acceleration windows, speed gaps, mass, kinetic energy and time-weighted fuel estimates passed.")
    }
}
