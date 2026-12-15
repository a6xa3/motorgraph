import Foundation

/// One observation, from ignition-on through the first engine stop. These
/// thresholds describe sampling quality, not an OEM thermostat specification.
struct ThermostatAnalysis {
    enum Start: String {
        case waiting = "Ожидаем данные"
        case cranking = "Ждём устойчивые обороты"
        case ready = "Температуры близки"
        case warm = "Двигатель уже тёплый"
        case mismatch = "Температуры различаются"
        case awaitingAir = "Ждём показания температуры воздуха"
        case noAir = "Нет температуры воздуха"
        case noCoolant = "Нет температуры ОЖ"
        case noRPM = "Нет оборотов"
        case noStop = "Стоянка не подтверждена"
        case inProgress = "Запись началась после запуска"
        case gap = "Запуск попал в разрыв"
    }

    static let thresholds = [40, 60, 70, 80, 90]
    private static let freshness = 10.0
    private static let runningRPM = 400.0
    private(set) var start: Start = .waiting
    private(set) var startTime: Double?
    private(set) var running = false
    private(set) var stopped = false
    private(set) var initialCoolant: Double?
    private(set) var intake: Double?
    private(set) var ambient: Double?
    private(set) var lastCoolant: Double?
    private(set) var peak: Double?
    private(set) var elapsed: Double?
    private(set) var rate: Double?
    // Keep the original timestamps for the shared cursor. Re-adding a rounded
    // interval to the start could put it just before the actual packet.
    private(set) var crossings: [Int: Sample] = [:]
    var milestones: [Int: Double] {
        guard let startTime else { return [:] }
        return crossings.mapValues { $0.time - startTime }
    }
    private(set) var observed: DashWindow?
    private(set) var curve: [Sample] = []
    private(set) var moving: ClosedRange<Double>?
    private(set) var recent: ClosedRange<Double>?
    private(set) var interrupted = false
    private(set) var stale = false
    private(set) var simulated = false
    let vehicle: TripVehicle

    init(snapshot: DashboardSnapshot, vehicle: TripVehicle) {
        self.vehicle = vehicle
        let coolant = DashChannel.coolant
        let iat = DashChannel.from(pid: 0x0F)!
        let outside = DashChannel.from(pid: 0x46)!
        let series = snapshot.series
        let latest = snapshot.packet(at: .greatestFiniteMagnitude)
        let now = max(latest?.elapsed ?? 0, series.values.compactMap { $0.last?.time }.max() ?? 0)
        let rpm = series[.rpm] ?? []
        simulated = latest?.source == .simulated || rpm.first.flatMap(snapshot.packet(for:))?.source == .simulated
        let temperatures = series[coolant] ?? []
        let speeds = series[.speed] ?? []
        if snapshot.supported(.rpm) == false && rpm.isEmpty { start = .noRPM; return }
        if snapshot.supported(coolant) == false && temperatures.isEmpty { start = .noCoolant; return }

        // The last zero must precede the first positive RPM, including cranking.
        // Never use temperatures measured after cranking to certify a cold start.
        let first = rpm.firstIndex { ($0.value ?? -1) >= Self.runningRPM }
        let before = rpm[..<(first ?? rpm.count)]
        let began = first.map { rpm[$0].time }
        let zero = before.lastIndex { $0.value == 0 }
        let crank = zero.map { before[$0...] } ?? before
        let turning = crank.first { ($0.value ?? -1) > 0 }
        let boundary = (turning?.time ?? began)?.nextDown ?? now
        func baseline(_ channel: DashChannel) -> Double? {
            guard let sample = snapshot.lastSample(channel, at: boundary),
                  (began ?? now) - sample.time <= Self.freshness else { return nil }
            return sample.value
        }
        if let zero, rpm[zero].time <= boundary, (began ?? now) - rpm[zero].time <= Self.freshness,
           !crank.contains(where: { $0.value == nil }) {
            startTime = began
            initialCoolant = baseline(coolant)
            intake = baseline(iat)
            ambient = baseline(outside)
            if turning != nil && began == nil { start = .cranking }
            else if baseline(.speed) != 0 { start = .noStop }
            else if let initialCoolant {
                let air = [intake, ambient].compactMap { $0 }
                if initialCoolant >= 40 { start = .warm }
                else if began == nil && [iat, outside].contains(where: {
                    snapshot.supported($0) == true && snapshot.lastSample($0, at: boundary) == nil
                }) { start = .awaitingAir }
                else if air.isEmpty { start = .noAir }
                else if air.contains(where: { abs($0 - initialCoolant) > 10 }) { start = .mismatch }
                else { start = .ready }
            } else if began != nil || !temperatures.isEmpty { start = .noCoolant }
        } else if began != nil {
            start = zero == nil ? .inProgress : .gap
        }
        guard let first, let began else { return }
        let stop = rpm[first...].first { $0.value == 0 }?.time
        stopped = stop != nil
        running = !stopped
        let end = stop ?? now
        observed = DashWindow(start: began, end: end)
        elapsed = end - began

        // Only plot the same coolant samples that qualify for the statistics.
        // A failed sample invalidates a pairing until the next reply.
        var r = first, s = speeds.startIndex
        var previousTime = began
        var previousTemp = initialCoolant
        var lastValidTime: Double?
        var lastWindow: ClosedRange<Double>?
        var windowStart: Double?
        var motionCount = 0
        func include(_ value: Double, in band: ClosedRange<Double>?) -> ClosedRange<Double> {
            guard let band else { return value...value }
            return min(band.lowerBound, value)...max(band.upperBound, value)
        }
        for sample in temperatures where sample.time >= began {
            let t = sample.time
            if let stop, t >= stop { break }
            while r + 1 < rpm.count && rpm[r + 1].time <= t { r += 1 }
            while s < speeds.count && speeds[s].time <= t { s += 1 }
            if t - previousTime > Self.freshness {
                curve.append(Sample(time: t, value: nil))
                previousTemp = nil
                interrupted = true
                if t >= end - 120 { windowStart = nil; lastWindow = nil }
            }
            previousTime = t
            guard let ect = sample.value, t - rpm[r].time <= Self.freshness,
                  let n = rpm[r].value, n >= Self.runningRPM else {
                curve.append(Sample(time: t, value: nil))
                interrupted = true
                previousTemp = nil
                windowStart = nil
                lastWindow = nil
                continue
            }
            lastCoolant = ect
            lastValidTime = t
            curve.append(sample)
            let peakBefore = max(peak ?? -.infinity, initialCoolant ?? -.infinity)
            peak = max(peak ?? ect, ect)
            if s > 0, t - speeds[s - 1].time <= 3, let speed = speeds[s - 1].value, speed > 0 {
                motionCount += 1
                moving = include(ect, in: moving)
            }
            if t >= end - 120 {
                if windowStart == nil { windowStart = t }
                lastWindow = include(ect, in: lastWindow)
            }
            if startTime != nil, initialCoolant != nil, let previousTemp {
                for mark in Self.thresholds where crossings[mark] == nil &&
                    previousTemp < Double(mark) && ect >= Double(mark) && Double(mark) > peakBefore {
                    crossings[mark] = sample
                }
            }
            previousTemp = ect
        }
        if motionCount < 3 { moving = nil }
        guard let lastValidTime, let lastCoolant else {
            if end - began > Self.freshness { interrupted = true; stale = true }
            return
        }
        stale = end - lastValidTime > Self.freshness || previousTemp == nil
        if stale { interrupted = true }
        if !stale, end - began >= 120, let windowStart, end - windowStart >= 120 - Self.freshness {
            recent = lastWindow
        }
        if !simulated, !interrupted, let initialCoolant, let startTime, lastValidTime - startTime >= 60 {
            rate = (lastCoolant - initialCoolant) * 60 / (lastValidTime - startTime)
        }
    }

    var status: String {
        if stopped { return "Первый цикл завершён" }
        if running && stale { return "Нет свежих данных ОЖ" }
        if running { return start == .ready ? "Прогрев с холодного запуска" : "Частичное наблюдение" }
        return start == .ready ? "Исходные данные записаны" : start.rawValue
    }

    var summary: String {
        var parts = ["Термостат", status]
        if simulated { parts.append("ускоренная симуляция") }
        if running || stopped { parts.append(start.rawValue) }
        if let initialCoolant { parts.append("ОЖ до запуска \(dashNumber(initialCoolant, 0)) °C") }
        if let peak { parts.append("максимум \(dashNumber(peak, 0)) °C") }
        if let rate { parts.append("средний темп \(dashNumber(rate, 1)) °C/мин") }
        if interrupted { parts.append("есть разрывы") }
        return parts.joined(separator: " · ")
    }

    var report: [String: Any] {
        var object: [String: Any] = [
            "summary": summary, "vehicle": vehicle.rawValue, "simulation": simulated,
            "start_condition": start.rawValue, "observed_stop": stopped,
            "interrupted": interrupted, "stale": stale,
            "milestones_s": Dictionary(uniqueKeysWithValues: milestones.map { (String($0.key), $0.value) })
        ]
        object["start_elapsed_s"] = startTime
        object["observed_run_s"] = elapsed
        object["initial_coolant_c"] = initialCoolant
        object["initial_intake_c"] = intake
        object["initial_ambient_c"] = ambient
        object["last_coolant_c"] = lastCoolant
        object["peak_coolant_c"] = peak
        object["mean_rise_c_per_min"] = rate
        object["last_120s_min_c"] = recent?.lowerBound
        object["last_120s_max_c"] = recent?.upperBound
        object["moving_min_c"] = moving?.lowerBound
        object["moving_max_c"] = moving?.upperBound
        return object
    }
}
