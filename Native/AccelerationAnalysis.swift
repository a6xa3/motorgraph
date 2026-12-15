/// An independent change in translational kinetic energy over a measured
/// speed interval. No extrapolation to a standing start or to a target speed.
struct AccelerationAnalysis {
    struct Run {
        let start, end, focus: Double
        let startKMH, endKMH: Double
        let sampleCount: Int
        let fuelMeanPS: Double?

        var duration: Double { end - start }
        var gain: Double { endKMH - startKMH }

        /// For one tonne, Δ(v²) / (2 Δt) in SI units is numerically kW.
        var kineticPSPerTonne: Double {
            let v0 = startKMH / 3.6, v1 = endKMH / 3.6
            return (v1 * v1 - v0 * v0) / (2 * duration * 0.73549875)
        }

        func kineticPS(massKG: Double?) -> Double? {
            guard let massKG, massKG.isFinite, massKG > 0 else { return nil }
            let result = kineticPSPerTonne * (massKG / 1000)
            return result.isFinite && result > 0 ? result : nil
        }
    }

    let runs: [Run]

    init(snapshot: DashboardSnapshot) {
        let speed = snapshot.series[.speed] ?? []
        let power = snapshot.series[.power] ?? []
        var powerIndex = 0
        var points = [(time: Double, kmh: Double)]()
        var results = [Run]()

        func finish() {
            defer { points.removeAll(keepingCapacity: true) }
            guard points.count >= 4, let first = points.first, let last = points.last,
                  last.time - first.time + 1e-9 >= 3, last.kmh - first.kmh >= 15 else { return }
            let middle = first.time + (last.time - first.time) / 2
            let focus = points.min { abs($0.time - middle) < abs($1.time - middle) }!
            let mean = Self.meanPower(power, from: first.time, to: last.time, index: &powerIndex)
            results.append(Run(start: first.time, end: last.time, focus: focus.time,
                               startKMH: first.kmh, endKMH: last.kmh,
                               sampleCount: points.count, fuelMeanPS: mean))
        }

        for sample in speed {
            // Mode 01 PID 0D reports km/h in a single byte. Skip zero so a
            // standing or stale reading cannot define an apparent launch time.
            guard let kmh = sample.value, kmh > 0, kmh <= 255 else { finish(); continue }
            if let previous = points.last {
                let dt = sample.time - previous.time
                if dt <= 0 || dt > 2.5 + 1e-9 || kmh <= previous.kmh {
                    finish()
                } else if kmh - previous.kmh > 36 * dt + 1e-9 {
                    // Reject isolated jumps above 10 m/s² instead of ranking a spike.
                    finish()
                    continue
                }
            }
            points.append((sample.time, kmh))
        }
        finish()
        // Prefer comparable intervals, then speed gain, never peak power.
        runs = results.sorted {
            if ($0.fuelMeanPS != nil) != ($1.fuelMeanPS != nil) { return $0.fuelMeanPS != nil }
            if $0.gain != $1.gain { return $0.gain > $1.gain }
            if $0.duration != $1.duration { return $0.duration > $1.duration }
            return $0.start < $1.start
        }
    }

    /// Integrate the existing estimate on exactly [start, end]. Clip the first
    /// and final trapezoids at the speed timestamps. Require continuous coverage
    /// so a missing high-load section cannot turn into a smaller average.
    private static func meanPower(_ power: [Sample], from start: Double, to end: Double,
                                  index: inout Int) -> Double? {
        while index + 1 < power.count && power[index + 1].time <= start { index += 1 }
        guard index < power.count, power[index].time <= start else { return nil }
        var area = 0.0, left = start
        while index + 1 < power.count {
            let a = power[index], b = power[index + 1]
            let dt = b.time - a.time
            guard dt > 0, dt <= 1 + 1e-9, let p0 = a.value, let p1 = b.value,
                  p0 >= 0, p1 >= 0 else { return nil }
            let right = min(end, b.time)
            let from = p0 + (p1 - p0) * ((left - a.time) / dt)
            let to = p0 + (p1 - p0) * ((right - a.time) / dt)
            area += (from / 2 + to / 2) * (right - left)
            if right == end {
                let mean = area / (end - start)
                return mean.isFinite ? mean : nil
            }
            left = right
            index += 1
        }
        return nil
    }
}
