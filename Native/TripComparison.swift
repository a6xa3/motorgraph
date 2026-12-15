import Foundation

/// A positive offset places the start of B to the right of the start of A.
/// Both original timelines and their measurement values stay unchanged.
struct TripComparison {
    private struct SameTrip: LocalizedError {
        var errorDescription: String? { "Выбрана та же запись. Выберите другую поездку." }
    }

    static func candidates(_ entries: [TripEntry], excluding entry: TripEntry, simulated: Bool) -> [TripEntry] {
        entries.filter { $0.file != entry.file && $0.simulated == simulated }
    }

    static func load(_ target: TripEntry, excluding source: URL) throws -> TripData {
        // Resolve links and AFM sidecars off the main thread, only for the chosen pair.
        func recording(_ file: URL) -> URL {
            let url = file.resolvingSymlinksInPath()
            if url.lastPathComponent == "afm.csv", var csv = try? CSVReader(file: url, preview: true),
               TripMetadata.isSidecar(url, try? csv.next()) {
                return url.deletingLastPathComponent().appendingPathComponent("measurements.csv").resolvingSymlinksInPath()
            }
            return url
        }
        guard recording(source) != recording(target.file) else { throw SameTrip() }
        return try TripData.load(target.file, includeAnalysis: false)
    }

    static func common(_ first: TripData, _ second: TripData) -> [DashChannel] {
        guard first.afmSimulated == second.afmSimulated else { return [] }
        let other = Dictionary(uniqueKeysWithValues: second.dashboard.channels.map { ($0.id, $0) })
        // DashChannel equality alone compares only PID, including for imported CSV columns.
        var channels = first.dashboard.channels.filter { a in
            guard let b = other[a.id], a.unit == b.unit, a.scale == b.scale, a.title == b.title else { return false }
            return first.dashboard.peak(a) != nil && second.dashboard.peak(b) != nil
        }
        if let index = channels.firstIndex(of: .rpm) {
            channels.insert(channels.remove(at: index), at: 0)
        }
        return channels
    }

    static func reading(_ trip: TripData, _ channel: DashChannel, at time: Double) -> Sample? {
        // Allow sub-nanosecond roundoff when subtracting the shift (e.g. 0.3 − 0.1).
        guard let last = trip.dashboard.series[channel]?.last, time >= -1e-9, time <= last.time + 1e-9,
              let sample = trip.dashboard.lastSample(channel, at: time + 1e-9), sample.value != nil,
              time - sample.time <= trip.dashboard.displayAgeLimit(channel, at: time + 1e-9) else { return nil }
        return sample
    }

    struct Point {
        let index: Int
        let time: Double
        let value: Double
        let run: Int
    }

    /// Retain the first, last and both extremes per horizontal bin, in time order.
    /// Each point keeps its original run, so decimation cannot bridge a failed read.
    struct Trace {
        let points: [Point]
        let low: Double
        let high: Double
        let times: ClosedRange<Double>

        init?(_ rows: [Sample], channel: DashChannel) {
            guard let end = rows.last?.time else { return nil }
            var bin = -1, run = 0, output = [Point]()
            var first: Point?, last: Point?, low: Point?, high: Point?
            func flush() {
                var previous = -1
                let points = [first, low, high, last].compactMap { $0 }.sorted { $0.index < $1.index }
                for point in points where point.index != previous {
                    output.append(point)
                    previous = point.index
                }
            }
            for (i, sample) in rows.enumerated() {
                guard let value = sample.value else { continue }
                if !DashboardSnapshot.joinsPrevious(rows, at: i, channel: channel, liveLimit: nil) { run += 1 }
                let bucket = Int(1600 * (sample.time / max(0.001, end)))
                let point = Point(index: i, time: sample.time, value: value, run: run)
                if bucket != bin {
                    flush()
                    bin = bucket
                    first = point
                    low = point
                    high = point
                }
                if value < (low?.value ?? .infinity) { low = point }
                if value > (high?.value ?? -.infinity) { high = point }
                last = point
            }
            flush()
            guard let start = output.first, let finish = output.last else { return nil }
            points = output
            self.low = output.lazy.map(\.value).min()!
            self.high = output.lazy.map(\.value).max()!
            times = start.time...finish.time
        }
    }

    let id = UUID()
    let channel: DashChannel
    let a: Trace
    let b: Trace
    let low: Double
    let high: Double

    init?(_ first: [Sample], _ second: [Sample], channel: DashChannel) {
        guard let a = Trace(first, channel: channel), let b = Trace(second, channel: channel) else { return nil }
        self.channel = channel
        self.a = a
        self.b = b
        low = min(a.low, b.low)
        high = max(a.high, b.high)
    }

    func overlap(offset: Double) -> ClosedRange<Double>? {
        let start = max(a.times.lowerBound, b.times.lowerBound + offset)
        let end = min(a.times.upperBound, b.times.upperBound + offset)
        return start <= end + 1e-9 ? start...max(start, end) : nil
    }
}
