import Foundation

/// Fuel and distance of a trip, counted only over the stretches where both were being read, so that a gap
/// in the recording does not bend the average. Time at standstill counts, as in the car's own computer.
/// shortcut: fuel cut on overrun is not seen without PID 5E, so coasting reads a little high.
struct TripFuel {
    let litres: Double
    let idleLitres: Double
    let kilometres: Double
    let seconds: Double
    let channel: DashChannel
    /// Half a kilometre is the least that makes an average worth showing.
    var per100: Double? { kilometres >= 0.5 ? litres / kilometres * 100 : nil }

    init?(_ data: DashboardSnapshot) {
        channel = data.peak(.fuelRate) != nil ? .fuelRate : .mafFuel
        guard let samples = data.series[channel], data.series[.speed] != nil else { return nil }
        // An estimate is empty for a moment whenever air and lambda arrive apart, so only the length of a pause counts.
        let rates = samples.compactMap { sample in sample.value.map { (time: sample.time, value: $0) } }
        func speed(_ time: Double) -> Double? { // It can arrive as rarely as once in almost 10 seconds.
            guard let sample = data.lastSample(.speed, at: time), time - sample.time <= 10 else { return nil }
            return sample.value
        }
        var litres = 0.0, idle = 0.0, distance = 0.0, seconds = 0.0
        for (a, b) in zip(rates, rates.dropFirst()) {
            let step = b.time - a.time
            guard step > 0, step <= 3, let before = speed(a.time), let after = speed(b.time) else { continue }
            let burned = (a.value + b.value) / 2 * step / 3600
            litres += burned
            if before == 0 && after == 0 { idle += burned }
            distance += (before + after) / 2 * step / 3600
            seconds += step
        }
        guard seconds > 0, litres > 0 else { return nil }
        (self.litres, idleLitres, kilometres, self.seconds) = (litres, idle, distance, seconds)
    }
}
