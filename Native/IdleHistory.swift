import Foundation

/// One vote per trip, independent of recording length and polling speed.
struct IdleHistory {
    static let channels: [DashChannel] = [.ltft, .ltftB2, .stft, .stftB2, .maf, .rail, .railAbsolute, .rpm]

    struct Row {
        let channel: DashChannel
        let current: Double
        let previous: [Double]  // newest first, up to six earlier trips

        var typical: Double? { IdleHistory.median(previous) }

        // Two successive readings outside the entire preceding range. This
        // is a bookmark for review, not a component failure prediction.
        var repeatedShift: Bool {
            guard previous.count >= 4, let last = previous.first else { return false }
            let reference = Array(previous.dropFirst())
            guard let baseline = IdleHistory.median(reference),
                  let low = reference.min(), let high = reference.max() else { return false }
            let threshold = channel.unit == "%" ? 5 : abs(baseline) * 0.1
            guard threshold > 0 else { return false }
            let higher = min(current, last), lower = max(current, last)
            return (higher > high && higher - baseline >= threshold)
                || (lower < low && baseline - lower >= threshold)
        }
    }

    let rows: [Row]
    let compared: Int
    let unreadable: Int
    var changed: [Row] { rows.filter(\.repeatedShift) }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[(sorted.count - 1) / 2] / 2 + sorted[sorted.count / 2] / 2
    }

    static func summarize(_ snapshot: DashboardSnapshot) -> [DashChannel: Double] {
        guard let coolant = DashChannel.from(pid: 5), let rpm = snapshot.series[.rpm],
              snapshot.series[.speed] != nil, snapshot.series[coolant] != nil else { return [:] }
        var windows = [ClosedRange<Double>]()
        var start: Double?, end = 0.0
        func finish() {
            if let start, end - start >= 10 { windows.append(start...end) }
            start = nil
        }
        for sample in rpm {
            if sample.time - end > 1 { finish() }
            guard let rpm = sample.value, (550...1100).contains(rpm),
                  let speed = snapshot.lastSample(.speed, at: sample.time), sample.time - speed.time <= 3,
                  speed.value == 0, let temperature = snapshot.lastSample(coolant, at: sample.time),
                  sample.time - temperature.time <= 10, let degrees = temperature.value, degrees >= 80 else {
                finish()
                continue
            }
            if start == nil { start = sample.time }
            end = sample.time
        }
        finish()
        guard !windows.isEmpty else { return [:] }
        var result: [DashChannel: Double] = [:]
        for channel in channels {
            guard let samples = snapshot.series[channel] else { continue }
            var idx = 0, valid = [Double]()
            for sample in samples {
                while idx < windows.count && sample.time > windows[idx].upperBound { idx += 1 }
                if idx == windows.count { break }
                if windows[idx].contains(sample.time), let value = sample.value { valid.append(value) }
            }
            if valid.count >= 5 { result[channel] = median(valid) }
        }
        return result
    }

    static func load(snapshot: DashboardSnapshot, entry: TripEntry, entries: [TripEntry]) throws -> Self {
        let current = summarize(snapshot)
        var previous: [DashChannel: [Double]] = [:]
        var compared = 0, unreadable = 0
        if !current.isEmpty && entry.vehicle != .unspecified && !entry.simulated {
            let candidates = entries.filter {
                $0.vehicle == entry.vehicle && !$0.simulated && $0.date < entry.date && $0.id != entry.id
            }.sorted { $0.date > $1.date }
            for other in candidates.prefix(12) {
                try Task.checkCancellation()
                guard let trip = try? TripData.load(other.file, includeAnalysis: false) else {
                    unreadable += 1
                    continue
                }
                guard !trip.afmSimulated && !trip.externalAFM else { continue }
                let values = summarize(trip.dashboard).filter { current[$0.key] != nil }
                guard !values.isEmpty else { continue }
                compared += 1
                for (channel, value) in values { previous[channel, default: []].append(value) }
                if compared == 6 { break }
            }
        }
        let rows = channels.compactMap { channel in
            current[channel].map { Row(channel: channel, current: $0, previous: previous[channel] ?? []) }
        }
        return Self(rows: rows, compared: compared, unreadable: unreadable)
    }
}
