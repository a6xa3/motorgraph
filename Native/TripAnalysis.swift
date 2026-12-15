import Foundation

/// Descriptive bookmarks in an existing recording. These filters are not ECU
/// limits and never generate fault codes or change how the vehicle is queried.
struct TripAnalysis {
    enum Kind: String, CaseIterable {
        case lamp = "Check Engine"
        case misfires = "Пропуски"
        case trims = "Коррекции"
        case lambda = "Смесь"
        case pressure = "Рампа"
    }

    struct Event {
        enum Detail {
            case lamp
            case counter(from: Int, to: Int)
            case trim(percent: Double)
            case mixture(actual: Double, target: Double)
            case fall(from: Double, to: Double)
        }
        let kind: Kind
        let channel: DashChannel
        let start: Double
        let end: Double
        let focus: Double
        let detail: Detail
    }

    private(set) var events: [Event] = []
    private(set) var assessed = Set<Kind>()
    private(set) var initialCounts = [Int: Int]()
    private(set) var lambdaPairs = 0
    private(set) var counts: [Kind: Int] = [:]

    init(_ snapshot: DashboardSnapshot) {
        let series = snapshot.series
        if let lamp = DashChannel.from(pid: 1), let readings = series[lamp] {
            var lit = false
            for sample in readings {
                guard let value = sample.value, value == 0 || value == 1 else { continue }
                assessed.insert(.lamp)
                if value == 1 && !lit {
                    events.append(Event(kind: .lamp, channel: lamp, start: sample.time,
                                        end: sample.time, focus: sample.time, detail: .lamp))
                }
                lit = value == 1
            }
        }
        for cylinder in 1...8 {
            guard let channel = DashChannel.from(pid: 0x06A1 + cylinder), let rows = series[channel] else { continue }
            var previous: (time: Double, count: Int)?
            for row in rows {
                guard let value = row.value, let count = Int(exactly: value), (0...65535).contains(count) else {
                    previous = nil
                    continue
                }
                if initialCounts[cylinder] == nil { initialCounts[cylinder] = count }
                if let before = previous, row.time > before.time, count >= before.count {
                    assessed.insert(.misfires)
                    if count > before.count {
                        events.append(Event(kind: .misfires, channel: channel, start: before.time,
                                            end: row.time, focus: row.time, detail: .counter(from: before.count, to: count)))
                    }
                }
                previous = (row.time, count)
            }
        }
        for channel in [DashChannel.ltft, .ltftB2, .stft, .stftB2] {
            guard let rows = series[channel] else { continue }
            let values = rows.lazy.map { point -> Observation? in
                guard let value = point.value, (-100..<100).contains(value) else { return nil }
                return Observation(time: point.time, channel: channel, delta: value, detail: .trim(percent: value))
            }
            sustained(values, kind: .trims, minimumDuration: 10, maxGap: 10, threshold: 15)
        }
        if let measured = series[.lambda], let targets = series[.commandedLambda] {
            let pairs = Self.match(measured, targets)
            lambdaPairs = pairs.reduce(0) { $0 + ($1 == nil ? 0 : 1) }
            sustained(pairs, kind: .lambda, minimumDuration: 0.4, maxGap: 1, threshold: 0.10)
        }
        for channel in [DashChannel.rail, .railAbsolute] {
            if let rows = series[channel] { pressure(rows, channel: channel) }
        }
        events.sort { $0.focus == $1.focus ? $0.channel.id < $1.channel.id : $0.focus < $1.focus }
        for event in events { counts[event.kind, default: 0] += 1 }
    }

    private struct Observation {
        let time: Double
        let channel: DashChannel
        let delta: Double
        let detail: Event.Detail
    }

    // In older files either PID may come first. Match neighbouring measurements
    // once, prefer exact pairs and focus the later point so both values are visible.
    private static func match(_ actuals: [Sample], _ targets: [Sample]) -> [Observation?] {
        var i = 0, j = 0
        var result = [Observation?]()
        while i < actuals.count && j < targets.count {
            let a = actuals[i], b = targets[j]
            let skew = abs(a.time - b.time)
            if a.time < b.time && (skew > 0.25 + 1e-9 ||
                (i + 1 < actuals.count && abs(actuals[i + 1].time - b.time) < skew)) {
                i += 1
                result.append(nil)
                continue
            }
            if b.time < a.time && (skew > 0.25 + 1e-9 ||
                (j + 1 < targets.count && abs(targets[j + 1].time - a.time) < skew)) {
                j += 1
                result.append(nil)
                continue
            }
            i += 1
            j += 1
            guard let actual = a.value, let target = b.value,
                  actual > 0, actual < 1.99, target > 0, target < 1.99 else {
                result.append(nil)
                continue
            }
            result.append(Observation(time: max(a.time, b.time), channel: a.time >= b.time ? .lambda : .commandedLambda,
                                      delta: actual - target, detail: .mixture(actual: actual, target: target)))
        }
        return result
    }

    /// Require both elapsed time and distinct readings. Track coverage separately
    /// so that a short or fragmented recording cannot pass as a clean check.
    private mutating func sustained(_ rows: some Sequence<Observation?>, kind: Kind,
                                    minimumDuration: Double, maxGap: Double, threshold: Double) {
        var peak: Observation?
        var start = 0.0, end = 0.0, size = 0
        var first: Double?, previous: Double?, validCount = 0
        func finish() {
            defer { peak = nil; size = 0 }
            guard let peak, size >= 3, end - start + 1e-9 >= minimumDuration else { return }
            events.append(Event(kind: kind, channel: peak.channel, start: start, end: end,
                                focus: peak.time, detail: peak.detail))
        }
        for row in rows {
            guard let row else {
                finish()
                first = nil
                previous = nil
                validCount = 0
                continue
            }
            if let previous, row.time <= previous || row.time - previous > maxGap + 1e-9 {
                finish()
                first = nil
                validCount = 0
            }
            if first == nil { first = row.time }
            previous = row.time
            validCount += 1
            if let first, validCount >= 3 && row.time - first + 1e-9 >= minimumDuration { assessed.insert(kind) }
            guard abs(row.delta) + 1e-9 >= threshold else { finish(); continue }
            if let peak, peak.delta.sign != row.delta.sign { finish() }
            if size == 0 { start = row.time }
            end = row.time
            size += 1
            if abs(row.delta) > abs(peak?.delta ?? 0) { peak = row }
        }
        finish()
    }

    // Compare like pressure references only. Keep the largest single measured
    // fall in each burst, with the exact two timestamps that supplied it.
    private mutating func pressure(_ rows: [Sample], channel: DashChannel) {
        var maxima = [(time: Double, value: Double)]()
        var head = 0
        var best: (drop: Double, event: Event)?
        var lastHit: Double?
        func finish() {
            if let best { events.append(best.event) }
            best = nil
            lastHit = nil
        }
        for row in rows {
            guard let value = row.value, value >= 0 else {
                finish()
                maxima.removeAll(keepingCapacity: true)
                head = 0
                continue
            }
            if let lastHit, row.time - lastHit > 1 + 1e-9 { finish() }
            while head < maxima.count && row.time - maxima[head].time > 1 + 1e-9 { head += 1 }
            if head > 64 && head * 2 >= maxima.count {
                maxima.removeFirst(head)
                head = 0
            }
            if head < maxima.count, row.time > maxima[head].time {
                assessed.insert(.pressure)
                let high = maxima[head]
                let drop = high.value - value
                if drop + 1e-9 >= max(20, high.value * 0.20) {
                    lastHit = row.time
                    if drop > (best?.drop ?? 0) {
                        best = (drop, Event(kind: .pressure, channel: channel, start: high.time, end: row.time,
                                            focus: row.time, detail: .fall(from: high.value, to: value)))
                    }
                }
            }
            while maxima.count > head, let last = maxima.last, last.value <= value { maxima.removeLast() }
            maxima.append((row.time, value))
        }
        finish()
    }
}
