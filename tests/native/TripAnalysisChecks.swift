private struct FailedCheck: Error, CustomStringConvertible { let description: String }

/// Boundaries here describe the bookmark filters, not vehicle specifications.
@main
enum TripAnalysisChecks {
    private typealias Rows = [(Double, Double?)]
    private static let lamp = DashChannel.from(pid: 0x01)!
    private static let first = DashChannel.from(pid: 0x06A2)!
    private static let eighth = DashChannel.from(pid: 0x06A9)!

    private static func check(_ success: Bool, _ message: String) throws {
        if !success { throw FailedCheck(description: message) }
    }

    private static func analyze(_ series: (DashChannel, Rows)...) -> TripAnalysis {
        var data = DashboardSnapshot()
        for (channel, rows) in series {
            for (time, value) in rows { data.append(Sample(time: time, value: value), to: channel) }
        }
        return TripAnalysis(data)
    }

    private static func coverage() throws {
        let empty = analyze()
        try check(empty.assessed.isEmpty && empty.events.isEmpty && empty.counts.isEmpty, "Empty trip")
        let invalid = analyze((lamp, [(0, nil), (1, 2)]), (first, [(0, -1), (1, 1.5), (2, 65536)]),
                              (.rail, [(0, 100), (0.25, nil), (0.5, 50)]),
                              (.stft, [(0, -25), (5, .nan), (10, -20)]),
                              (.commandedLambda, [(1, 1)]), (.lambda, [(1, .infinity)]))
        try check(invalid.assessed.isEmpty && invalid.events.isEmpty && invalid.initialCounts.isEmpty
                  && invalid.lambdaPairs == 0, "Invalid samples must not become zeros or bridge missing data")
        let valid = analyze((lamp, [(0, 0)]), (first, [(10, 0), (80, 0)]),
                            (.rail, [(1, 0), (2, 0)]), (.ltft, [(0, 0), (5, 0), (10, 0)]),
                            (.commandedLambda, [(0, 1), (0.2, 1), (0.4, 1)]),
                            (.lambda, [(0, 1), (0.2, 1), (0.4, 1)]))
        try check(valid.assessed == Set(TripAnalysis.Kind.allCases) && valid.events.isEmpty
                  && valid.initialCounts == [1: 0] && valid.lambdaPairs == 3, "Measured zeros and clean coverage")
    }

    private static func pressure() throws {
        let sparse = analyze((.rail, [(0, 150), (1.00001, 50)]), (.railAbsolute, [(0.5, 30)]))
        try check(sparse.assessed.isEmpty && sparse.events.isEmpty, "Mixed references or expired maximum")
        for invalid: Double? in [nil, -1, .infinity] {
            let gap = analyze((.rail, [(0, 150), (0.2, invalid), (0.4, 30)]))
            try check(gap.events.isEmpty && gap.assessed.isEmpty, "Invalid pressure bridged a drop")
        }
        let near = analyze((.rail, [(0, 80), (1, 60.001)]), (.railAbsolute, [(0, 150), (1, 120.001)]))
        try check(near.assessed == [.pressure] && near.events.isEmpty, "Both 20 bar and 20% are required")
        let edges = analyze((.rail, [(0, 80), (1, 60)]), (.railAbsolute, [(0, 150), (1, 120)]))
        try check(edges.events.map(\.channel) == [.rail, .railAbsolute] && edges.counts[.pressure] == 2,
                  "Inclusive windows, independent channels and stable ordering for equal focus times")

        // The peak is not necessarily the previous reading. Keep the strongest fall in a burst.
        let burst = analyze((.rail, [(0, 125), (0.25, 100), (0.5, 85), (1, 95),
                                     (1.5, 100), (2, 80), (3, 140), (3.01, 105)]))
        try check(burst.events.map(\.start) == [0, 3] && burst.events.map(\.end) == [0.5, 3.01]
                  && burst.events.map(\.focus) == [0.5, 3.01], "Grouping at 1 s and splitting beyond 1 s")
        guard case .fall(from: 125, to: 85) = burst.events[0].detail else {
            throw FailedCheck(description: "The peak and low must belong to the same fall")
        }
        let split = analyze((.rail, [(0, 100), (0.1, 60), (0.2, nil), (0.3, 130), (0.4, 85)]))
        try check(split.counts[.pressure] == 2, "A failed packet must break a burst")
        var long: Rows = (0...500).map { (Double($0) / 4, 200 - Double($0) / 4) }
        long.append((125.25, 50))
        let tail = analyze((.rail, long))
        try check(tail.events.map(\.start) == [124.25], "A rolling maximum survived beyond its window")
    }

    private static func mixture() throws {
        let timing = analyze((.commandedLambda, [(0.1, 1), (1, 1), (2, 1), (2.1, nil), (3, 1), (4.25001, 1)]),
                             (.lambda, [(0.35, 1), (1.25001, 1), (2.2, 1), (3, 1), (3.1, 1), (4, 1)]))
        try check(timing.lambdaPairs == 2 && timing.assessed.isEmpty,
                  "No stale, reused or superseded target. Include age 250 ms")
        let chosen = analyze((.commandedLambda, [(0, 0.7), (0.1, 0.95), (0.4, 1), (0.55, 1)]),
                             (.lambda, [(0.15, 0.7), (0.4, 0.9), (0.55, 0.9)]))
        try check(chosen.lambdaPairs == 3 && chosen.assessed == [.lambda] && chosen.events.count == 1
                  && chosen.events[0].focus == 0.15 && chosen.events[0].channel == .lambda
                  && chosen.events[0].end == 0.55,
                  "Latest past target, inclusive 0.10 deviation and 0.4 s duration")
        guard case .mixture(actual: 0.7, target: 0.95) = chosen.events[0].detail else {
            throw FailedCheck(description: "A superseded target leaked into the selected pair")
        }
        // Early archives sampled the measured ratio before requesting its target.
        let reversed = analyze((.lambda, [(0, 1.1), (0.6, 1.2), (1.2, 1.1)]),
                               (.commandedLambda, [(0.25, 1), (0.85, 1), (1.45, 1)]))
        try check(reversed.lambdaPairs == 3 && reversed.events.count == 1
                  && reversed.events[0].channel == .commandedLambda && reversed.events[0].focus == 0.85
                  && reversed.events[0].start == 0.25 && reversed.events[0].end == 1.45,
                  "Each comparison becomes visible only after its second reading")
        guard case .mixture(actual: 1.2, target: 1) = reversed.events[0].detail else {
            throw FailedCheck(description: "Reversing the poll order must preserve which value is measured")
        }
        let mixedOrder = analyze((.lambda, [(1, 1.1), (1.5, 1.3), (2, 1.1)]),
                                 (.commandedLambda, [(0.9, 1), (1.6, 1), (1.9, 1)]))
        try check(mixedOrder.events.map(\.channel) == [.commandedLambda]
                  && mixedOrder.events[0].focus == 1.6 && mixedOrder.events[0].end == 2,
                  "Cursor channel belongs to the peak pair, independent of the last pair's order")
        let reused = analyze((.lambda, [(0, 1.2)]), (.commandedLambda, [(0, 1), (0.1, 1), (0.2, 1)]))
        try check(reused.lambdaPairs == 1 && reused.assessed.isEmpty, "Do not reuse one measured value")
        func paired(_ rows: Rows) -> TripAnalysis {
            analyze((.commandedLambda, rows.map { ($0.0, 1) }), (.lambda, rows))
        }
        for rows: Rows in [[(0, 1.2), (0.2, 1.2), (0.39999, 1.2)],
                           [(0, 1.2), (0.2, 1.2), (1.20001, 1.2)],
                           [(0, 1.2), (0, 1.2), (0.4, 1.2)]] {
            let result = paired(rows)
            try check(result.assessed.isEmpty && result.events.isEmpty, "Short, interrupted or repeated timestamps")
        }
        for invalid: Double? in [nil, 0, 1.99, 2] {
            let bad: Rows = [(0, 1.2), (0.2, invalid), (0.4, 1.2), (0.6, 1.2)]
            for result in [paired(bad), analyze((.commandedLambda, bad), (.lambda, bad.map { ($0.0, 1) }))] {
                try check(result.lambdaPairs == 3 && result.events.isEmpty && result.assessed.isEmpty,
                          "Invalid or saturated sample on either side interrupts the sequence")
            }
        }
        for middle in [0.8, 1.09999] {
            let interrupted = paired([(0, 1.2), (0.2, middle), (0.4, 1.2), (0.6, 1.2)])
            try check(interrupted.assessed == [.lambda] && interrupted.events.isEmpty,
                      "Different signs or a below-threshold value cannot be stitched together")
        }
    }

    private static func trims() throws {
        let separate = analyze((.ltft, [(0, -16), (5, -16)]), (.ltftB2, [(10, -16)]),
                               (.stft, [(0, 16), (10, 16)]), (.stftB2, [(5, 16)]))
        try check(separate.assessed.isEmpty && separate.events.isEmpty, "Never pool banks or trim types")
        let signed = analyze((.ltftB2, [(0, -15), (5, -23), (10, -15), (11, 15), (12, 17), (21, 15)]),
                             (.stftB2, [(0, 15), (10, 19), (11, 15)]),
                             (.stft, [(0, 15), (5, 14.999), (10, 15)]))
        try check(signed.events.map(\.channel) == [.ltftB2, .stftB2, .ltftB2]
                  && signed.events.map(\.focus) == [5, 10, 12] && signed.counts[.trims] == 3,
                  "Inclusive 15%, 10 s duration, 10 s gap and reversal of sign")
        guard case .trim(percent: -23) = signed.events[0].detail else {
            throw FailedCheck(description: "Peak trim must preserve its sign")
        }
        for rows: Rows in [[(0, 15), (5, 15), (9.99999, 15)], [(0, 15), (1, 15), (11.00001, 15)],
                           [(0, 15), (5, 100), (10, 15)], [(0, 15), (0, 15), (10, 15)]] {
            let result = analyze((.ltft, rows))
            try check(result.assessed.isEmpty && result.events.isEmpty, "Insufficient trim coverage")
        }
    }

    private static func countersAndLamp() throws {
        let reset = analyze((first, [(0, 4), (1, 0)]), (eighth, [(5, 0), (5, 1)]))
        try check(reset.assessed.isEmpty && reset.initialCounts == [1: 4, 8: 0] && reset.events.isEmpty,
                  "A reset or simultaneous readings do not establish an observed interval")
        let interrupted = analyze((first, [(0, 0), (1, 1.5), (2, 2)]),
                                  (eighth, [(0, 65535), (1, 0), (2, 1)]))
        try check(interrupted.initialCounts == [1: 0, 8: 65535] && interrupted.events.map(\.channel) == [eighth]
                  && interrupted.events[0].start == 1, "Invalid counter breaks continuity. A reset starts a new baseline")
        let result = analyze((first, [(0, nil), (1, 4), (81, 6), (83, 0), (84, 0), (95, 1)]),
                             (eighth, [(1, 0), (2, nil), (5, 4), (9, 5)]),
                             (lamp, [(0, 1), (1, 1), (2, nil), (3, 2), (4, 1), (5, 0), (7, 1)]))
        try check(result.initialCounts == [1: 4, 8: 0] && result.counts == [.misfires: 3, .lamp: 2],
                  "Existing counts, loss of a counter reading or an unknown MIL state are not new events")
        try check(result.events.map(\.focus) == [0, 7, 9, 81, 95]
                  && result.events.map(\.channel) == [lamp, lamp, eighth, first, first],
                  "Chronology across independent cylinders and observed MIL activations")
        let increment = result.events[3]
        guard case .counter(from: 4, to: 6) = increment.detail else {
            throw FailedCheck(description: "Keep both readings of a multi-count increase")
        }
        try check(increment.start == 1 && increment.end == 81 && result.events[4].start == 84,
                  "Use the entire interval since the preceding valid reading, including after a reset")
    }

    private static func decimalBoundaries() throws {
        // Decimal timestamps parsed from CSV may differ by one extra floating-point bit.
        let result = analyze((.rail, [(1.2, 100), (2.2, 80)]),
                             (.ltft, [(0, 15), (6.1, 15), (16.1, 15)]),
                             (.commandedLambda, [(0.5, 1), (1.2, 1), (2.2, 1)]),
                             (.lambda, [(0.5, 0.9), (1.2, 0.9), (2.2, 0.9)]))
        try check(result.counts == [.pressure: 1, .lambda: 1, .trims: 1], "Exact decimal gaps of 1 and 10 s")
        let grouped = analyze((.rail, [(1, 100), (1.2, 80), (2, 120), (2.2, 90)]))
        try check(grouped.events.map(\.focus) == [2.2], "Group two falls one decimal second apart")
    }

    static func main() throws {
        try coverage()
        try pressure()
        try mixture()
        try trims()
        try countersAndLamp()
        try decimalBoundaries()
        print("Trip analysis filters, coverage, timing, independent channels and event details passed.")
    }
}
