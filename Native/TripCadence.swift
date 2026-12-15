/// Intervals on the recorded elapsed-time axis. These include the poll schedule
/// and any failed reads between valid values, not just transport time.
struct TripCadence {
    let channel: DashChannel
    let validCount: Int
    let invalidCount: Int
    let frequencyHz: Double?
    let medianInterval: Double?
    let p95Interval: Double?
    let longestInterval: Double?
    let gapEnd: Double?

    static func report(_ snapshot: DashboardSnapshot) -> [TripCadence] {
        let series = snapshot.series
        // Reuse a single channel's scratch space, even for long recordings.
        var intervals = [Double]()
        return snapshot.channels.compactMap { channel in
            guard channel.id >= 0, let rows = series[channel] else { return nil }
            intervals.removeAll(keepingCapacity: true)
            intervals.reserveCapacity(rows.count)
            var valid = 0
            var previous: Double?
            var first: Double?
            var longest = 0.0
            var gapEnd: Double?
            for row in rows where row.value != nil {
                valid += 1
                if first == nil { first = row.time }
                // Coarse timestamps can coincide. Count both readings without
                // inventing a sampling rate below the recording's resolution.
                if let previous, row.time > previous {
                    let interval = row.time - previous
                    intervals.append(interval)
                    if interval > longest {
                        longest = interval
                        gapEnd = row.time
                    }
                }
                previous = row.time
            }

            var median: Double?
            var p95: Double?
            if !intervals.isEmpty {
                intervals.sort()
                let n = intervals.count
                let lower = intervals[(n - 1) / 2], upper = intervals[n / 2]
                median = lower + (upper - lower) / 2
                // Nearest rank, ceil(0.95 * n), computed exactly for every n.
                p95 = intervals[n - n / 20 - 1]
            }
            let span = (previous ?? 0) - (first ?? 0)
            let frequency = span > 0 ? Double(intervals.count) / span : nil
            return TripCadence(channel: channel, validCount: valid, invalidCount: rows.count - valid,
                               frequencyHz: frequency.flatMap { $0.isFinite ? $0 : nil },
                               medianInterval: median, p95Interval: p95, longestInterval: intervals.last,
                               gapEnd: gapEnd)
        }
    }
}
