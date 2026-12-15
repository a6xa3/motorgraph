import Foundation

private struct FailedCheck: Error, CustomStringConvertible { let description: String }

@main
enum DashboardDataChecks {
    private static func check(_ success: Bool, _ message: String) throws {
        if !success { throw FailedCheck(description: message) }
    }

    private static func chartSelection() throws {
        var data = DashboardSnapshot()
        let basic = [0x0C, 0x05, 0x0D, 0x0F, 0x42]
        data.setSupportedMode01(Set(basic + [0x06, 0x07, 0x08, 0x09, 0x10, 0x59, 0x5E]))
        let first = data.defaultCharts(live: true, profile: .basic)
        try check(first.map(\.id) == basic, "Only requested cards before the first packet")
        for id in basic.reversed() {
            data.append(Sample(time: 1, value: 10), to: DashChannel.from(pid: id)!)
            try check(data.defaultCharts(live: true, profile: .basic) == first, "Cards moved as replies arrived")
        }
        data.append(Sample(time: 1, value: nil), to: .power)
        data.append(Sample(time: 1, value: nil), to: .mafFuel)
        try check(Set(data.defaultCharts(live: false, profile: nil)) == Set(first),
                  "Archive showed unrecorded ECM channels or empty estimates")
        let all = data.defaultCharts(live: true, profile: .analysis)
        try check(all == [.rpm, .stft, .ltft, .railAbsolute, .maf, .power], "Two banks and absolute pressure")
        let pressure = data.defaultCharts(live: true, profile: .pressure)
        try check(pressure.contains(.railAbsolute) && !pressure.contains(.rail) && !pressure.contains(.speed),
                  "Pressure profile added initial speed check or unavailable rail PID")
        data.setSupportedMode01([0x0C, 0x24, 0x10])
        try check(data.defaultCharts(live: true, profile: .extended) == [.rpm, .lambda],
                  "Extended profile must use the selected oxygen PID without adding MAF")
        try check(data.defaultCharts(live: true, profile: .analysis) == [.rpm, .lambda, .power, .mafFuel, .maf, .airPerRevolution],
                  "Alternative oxygen PID enables MAF estimates")
        data.setSupportedMode01([0x0C, 0x06, 0x07, 0x08, 0x09, 0x10, 0x23])
        try check(data.defaultCharts(live: true, profile: .analysis) == [.rpm, .stft, .ltft, .rail, .maf, .airPerRevolution],
                  "Air per revolution is visible on the two-bank dashboard without wideband lambda or fuel rate")
        data.setSupportedMode01([0x0C, 0x24, 0x34, 0x10])
        let fuel = data.defaultCharts(live: true, profile: .fuel)
        try check(fuel.filter { $0 == .lambda }.count == 1, "Duplicate oxygen cards")
    }

    private static func cadence() throws {
        var data = DashboardSnapshot()
        for time in [0.0, 1.18, 2.36, 3.54, 4.72, 12, 13.18, 14.36] {
            let point = Sample(time: time, value: time == 13.18 ? nil : 1)
            data.append(point, to: .stft)
            data.append(point, to: .power)
        }
        let rows = data.series[.stft]!
        let limit = data.displayAgeLimit(.stft, at: 4.72)
        try check(data.displayAgeLimit(.stft, at: 1.18) == 1 && (1.18..<2.36).contains(limit),
                  "Newer packets influenced the cursor or slow polling was treated as stale")
        try check(data.displayAgeLimit(.power, at: 4.72) == 1 &&
                  !DashboardSnapshot.joinsPrevious(rows, at: 4, channel: .power, liveLimit: nil),
                  "Presentation cadence leaked into derived channels")
        for i in 1..<rows.count {
            try check(DashboardSnapshot.joinsPrevious(rows, at: i, channel: .stft, liveLimit: nil) == (i <= 4),
                      "Unplanned pause or failed sample joined at index \(i)")
        }
        try check(DashboardSnapshot.joinsPrevious(Array(rows.prefix(2)), at: 1, channel: .stft, liveLimit: limit),
                  "Short visible window lost the established cadence")
        var fast = DashboardSnapshot()
        for time in [0.0, 0.1, 0.2, 0.3, 8.0] { fast.append(Sample(time: time, value: 42), to: .rpm) }
        try check(fast.displayAgeLimit(.rpm, at: 8) == 1, "Single delayed reply changed fast RPM cadence")
    }

    private static func additionalChannels(_ file: URL) throws {
        let rows = [
            "elapsed_s,pid,parameter,value,unit,status,exchange_id",
            "1,0A,fuel_pressure,495,kPa,ok,1", "1,23,rail_pressure,4690,kPa,ok,1",
            "2,14,o2_b1s1_voltage,0.455,V,ok,2", "2,18,o2_b2s1_voltage,0.715,V,ok,2",
            "3,15,o2_b1s2_voltage,0.135,V,ok,3", "3,19,o2_b2s2_voltage,0.575,V,ok,3",
            "4,2F,fuel_level,36.1,%,ok,4", "4,32,evap_vapor_pressure,-23.25,Pa,ok,4",
            "5,3C,catalyst_temp_b1s1,422.2,C,ok,5", "5,3D,catalyst_temp_b2s1,439.3,C,ok,5",
            "6,51,fuel_type,1,code,ok,6", "6,63,reference_engine_torque,620,Nm,ok,6",
            "7,61,driver_demand_torque,0,%,ok,7", "7,62,actual_engine_torque,-7,%,ok,7",
            "8,06A6,misfires_cycle_cyl_5,0,count,ok,8", "8,06A6,misfires_ewma_cyl_5,2,count,ok,8",
            "9,06A6,misfires_ewma_cyl_5,3,count,ok,9", "9,06A6,misfires_cycle_cyl_5,0,count,ok,9",
            "10,06A6,misfires_cycle_cyl_5,1,count,ok,10", "10,06A6,misfires_ewma_cyl_5,,count,invalid_mode06,10",
            "11,06A6,misfires_ewma_cyl_4,17,count,ok,11"
        ]
        try rows.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let trip = try TripData.load(file)
        let data = trip.dashboard
        try check(data.lastValid(.fuelPressure, at: 1)?.value == 4.95 && data.lastValid(.rail, at: 1)?.value == 46.9 &&
                  data.companion(for: .rail) == nil, "Separate gauge and rail pressure channels in bar")
        try check(data.lastValid(.o2B1S1, at: 2)?.value == 0.455 && data.lastValid(.o2B2S2, at: 3)?.value == 0.575 &&
                  data.lastValid(.catalystB2, at: 5)?.value == 439.3 && !data.channels.contains(.lambda),
                  "Independent oxygen voltages and temperatures, no inferred lambda")
        for (lhs, rhs) in [(DashChannel.o2B1S1, DashChannel.o2B2S1), (.o2B1S2, .o2B2S2),
                           (.catalystB1, .catalystB2), (.driverTorque, .actualTorque)] {
            try check(data.companion(for: lhs) == rhs && data.companion(for: rhs) == lhs &&
                      lhs.unit == rhs.unit && lhs.scale == rhs.scale, "Symmetric chart overlays for \(lhs.title)")
        }
        try check(data.lastValid(DashChannel.from(pid: 0x2F)!, at: 4)?.value == 36.1 &&
                  data.stats(DashChannel.from(pid: 0x32)!)?.min == -23.25 &&
                  data.lastValid(.actualTorque, at: 7)?.value == -7 &&
                  data.lastValid(.driverTorque, at: 7)?.value == 0 &&
                  data.lastValid(.referenceTorque, at: 7)?.value == 620 && DashChannel.referenceTorque.unit == "Н·м" &&
                  DashChannel.from(pid: 0x51)?.isSessionConstant == true && DashChannel.referenceTorque.isSessionConstant,
                  "Signed EVAP, fuel and torque fields")
        let cycle = DashChannel.from(pid: 0x06A6)!
        let average = DashChannel.from(pid: 0x06A6, name: "misfires_ewma_cyl_5", unit: "count")!
        try check(cycle != average && data.series[cycle]?.map(\.value) == [0, 0, 1] &&
                  data.series[average]?.map(\.value) == [2, 3, nil] &&
                  data.lastValid(cycle, at: 9)?.packetIndex == data.lastValid(average, at: 9)?.packetIndex &&
                  data.stats(average)?.mean == 2.5 && trip.quality.invalidReadings == 1 && trip.quality.skippedRows == 1,
                  "Mode 06 tests share times but keep separate history and errors, regardless of CSV order")
        try check(trip.analysis?.initialCounts == [5: 0] && trip.analysis?.counts[.misfires] == 1 &&
                  trip.analysis?.events.first?.channel == cycle, "EWMA does not affect per-cycle misfire counts")
    }

    private static func airPerRevolution(_ file: URL) throws {
        let rows = [
            "elapsed_s,pid,value,status,exchange_id",
            "0,10,20,ok,1", "0,0C,1200,ok,1",    // MAF first in one reply
            "0.25,10,15,ok,2", "0.250001,10,10,ok,3",
            "0.3,10,10,ok,4", "0.3,0C,1200,ok,5",  // RPM in a later reply cannot fill a prior gap
            "0.31,10,10,ok,6", "0.32,0C,0,ok,7", "0.33,10,10,ok,8",
            "0.34,0C,1200,ok,9", "0.35,0C,,CAN ERROR,10", "0.36,10,10,ok,11",
            "0.37,0C,1200,ok,12", "0.38,10,,CAN ERROR,13", "0.39,10,10,ok,14",
            "0.40,0C,1200,ok,15", "0.40,10,655.35,ok,15",
            "0.41,0C,1200,ok,16", "0.41,10,0,ok,16"
        ]
        try rows.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let trip = try TripData.load(file)
        let data = trip.dashboard
        let samples = data.series[.airPerRevolution]!
        try check(samples.map(\.value) == [1, 0.75, nil, nil, 0.5, nil, nil, nil, nil, nil, nil, 0] &&
                  samples[1].time == 0.25 && samples[1].packetIndex == data.series[.maf]?[1].packetIndex &&
                  samples[5].time == 0.32 && data.stats(.airPerRevolution)?.mean == 0.5625,
                  "Per-revolution air needs a recent valid RPM, respects limits, gaps and engine stops")
        try check(trip.rowCount == rows.count - 1 && trip.quality.affectedPackets == 2 &&
                  !trip.cadence.contains(where: { $0.channel == .airPerRevolution }) &&
                  trip.peak == nil && trip.afm == nil, "Derived air cannot invent AFM events, power or extra ECU reads")
        var live = DashboardSnapshot()
        live.notePacket(at: 1, utcMicroseconds: 1_000_000)
        live.append(Sample(time: 1, value: 15), to: .maf)
        live.append(Sample(time: 1, value: 1200), to: .rpm)
        live.updateAirPerRevolution()
        live.notePacket(at: 1, utcMicroseconds: 1_000_001)
        live.append(Sample(time: 1, value: nil), to: .rpm)
        live.updateAirPerRevolution()
        live.notePacket(at: 1.1, utcMicroseconds: 1_100_000)
        live.append(Sample(time: 1.1, value: 16), to: .maf)
        live.updateAirPerRevolution()
        let points = live.series[.airPerRevolution]!
        try check(points.map(\.value) == [0.75, nil, nil] && live.packet(for: points[0])?.utcMicroseconds == 1_000_000 &&
                  live.packet(for: points[1])?.utcMicroseconds == 1_000_001,
                  "Live updates use packet identity and drop RPM after a read error")
    }

    static func main() throws {
        try chartSelection()
        try cadence()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("measurements.csv")
        try additionalChannels(file)
        try airPerRevolution(file)
        let base = "timestamp_utc,elapsed_s,pid,parameter,value,unit,status"
        let legacy = [
            base, "a,0.1,0C,rpm,3000,rpm,ok", "a,0.1,10,maf,50,g/s,ok",
            "a,0.1,24,oxygen,1.2,ratio,ok", "a,0.1,34,oxygen,1,ratio,ok",
            "a,0.1,44,commanded_lambda,0.95,ratio,ok", "a,0.1,23,rail_pressure,15200,kPa,ok",
            "b,0.3,06A4,misfires_cycle_cyl_3,1,count,ok", "c,0.5,06A4,misfires_cycle_cyl_3,,count,timeout",
            "d,0.6,ABCD,archived_channel,2.7,mV,ok", "e,1.5,34,oxygen,,ratio,no_data"
        ]
        try legacy.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let trip = try TripData.load(file)
        let data = trip.dashboard
        let misfires = DashChannel.from(pid: 0x06A4)!
        try check(data.channels.contains(misfires) && data.channels.count == 10 &&
                  data.lastValid(.airPerRevolution, at: 0.1)?.value == 1,
                  "Available channels including Mode 06 and air per revolution in legacy CSV")
        try check(data.series[.lambda]?.count == 2 && data.lastValid(.lambda, at: 0.1)?.value == 1 &&
                  data.lastValid(.commandedLambda, at: 0.1)?.value == 0.95, "Measured lambda normalized and target preserved")
        try check(data.lastSample(.rail, at: 0.1)?.value == 152 &&
                  data.lastSample(misfires, at: 0.5)?.value == nil &&
                  data.lastValid(misfires, at: 0.5)?.time == 0.3, "Units, failed point and last successful sample")
        let extra = data.channels.first { $0.id == 0xABCD }
        try check(extra?.title == "archived_channel" && extra?.unit == "mV", "Unknown channel retains CSV metadata")
        try check(abs((data.lastValid(.mafFuel, at: 0.1)?.value ?? 0) - 16.4361046432) < 0.00001 &&
                  data.peak(.power)?.value == trip.peak?.value && trip.reconstructedPower, "Legacy energy model")

        try [base, "a,1,06,stft_b1,-3.125,%,ok", "a,1,08,stft_b2,12.5,%,ok",
             "b,2,09,ltft_b2,-6.25,%,ok", "c,3,06A9,misfires_cycle_cyl_8,0,count,ok"]
            .joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let banks = try TripData.load(file).dashboard
        let eighth = DashChannel.from(pid: 0x06A9)!
        try check(banks.lastValid(.stftB2, at: 1)?.value == 12.5 && banks.lastValid(.stft, at: 1)?.value == -3.125 &&
                  banks.lastValid(.ltftB2, at: 2)?.value == -6.25 && banks.stats(eighth)?.min == 0 &&
                  eighth.title == "Пропуски за цикл · цилиндр 8" && !banks.channels.contains(misfires),
                  "Bank 2 and cylinder 8 retain their own values, labels and availability in the archive")

        let saved = [
            base + ",power_status,power_estimate_ps,power_source,maf_fuel_lph",
            "a,0,10,maf,50,g/s,ok,ok,64.8,maf_lambda,17.7",
            "a,0,24,oxygen,1,ratio,ok,,,,", "a,0,5E,engine_fuel_rate,21,L/h,ok,,,,",
            "b,0.5,34,oxygen,1,ratio,ok,ok,82,maf_lambda,22.4",
            "c,1,5E,engine_fuel_rate,,L/h,timeout,no_rpm,,,"
        ]
        try saved.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let archived = try TripData.load(file)
        try check(!archived.reconstructedPower && archived.dashboard.series[.power]?.count == 3 &&
                  archived.peak?.value == 64.8 && archived.dashboard.lastSample(.power, at: 0.5)?.value == nil,
                  "Saved model policy excludes unsynchronized MAF peak")
        try check(archived.dashboard.lastSample(.mafFuel, at: 0)?.value == 17.7 &&
                  archived.dashboard.lastSample(.mafFuel, at: 0.5)?.value == nil &&
                  archived.dashboard.lastSample(.fuelRate, at: 0)?.value == 21, "Independent saved and ECU fuel rates, without an unsynchronized MAF pair")

        let clockRows = [
            base + ",exchange_id,timestamp_source",
            "1970-01-02T00:00:00.123456+03:00,1,0C,rpm,3200,rpm,ok,10,host_received",
            "1970-01-02T00:00:00.123456+03:00,1,23,rail_pressure,15000,kPa,ok,10,host_received",
            "1970-01-01T23:59:59.456+0300,1,0C,rpm,,rpm,timeout,11,host_finished",
            "1970-01-01T20:00:00Z,2,0D,speed,27,km/h,ok,12,",
            "1970-01-01T20:00:00Z,2,0D,speed,29,km/h,ok,13,",
            ",3,0D,speed,33,km/h,ok,14,simulated",
            "1970-02-30T12:00:00Z,4,05,coolant,90,C,ok,15,transport_finished",
            "1969-12-31T23:59:59.999999Z,5,10,maf,2.37,g/s,ok,16,simulated",
            "1970-01-01T01:00:00+01,6,0C,rpm,,rpm,not_sent,,host_error"
        ]
        try clockRows.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let stamps = try TripData.load(file).dashboard
        let rpm = stamps.lastValid(.rpm, at: 4)!
        let measurement = stamps.packet(for: rpm)!
        let completed = stamps.packet(at: 1.7)!
        try check(stamps.packet(at: 0.99) == nil && measurement.utcMicroseconds == 75_600_123_456
                  && measurement.source == .hostReceived && measurement.fractionalDigits == 6,
                  "Microseconds and explicit timezone of the measured value")
        let local = measurement.formatted(in: TimeZone(secondsFromGMT: 10_800)!) ?? ""
        try check(local.contains("00:00:00,123456") && local.contains("UTC+03:00"), "Date formatting: \(local)")
        try check(stamps.packet(for: stamps.lastValid(.rail, at: 2)!)?.utcMicroseconds == measurement.utcMicroseconds
                  && stamps.lastValid(.rail, at: 2)?.packetIndex == rpm.packetIndex, "All members of one reply share a stamp")
        try check(completed.utcMicroseconds == 75_599_456_000 && completed.fractionalDigits == 3 &&
                  completed.elapsed == 1 && completed.source == .hostFinished &&
                  stamps.packet(for: stamps.lastSample(.rpm, at: 1)!)?.utcMicroseconds == completed.utcMicroseconds,
                  "Last same-elapsed event and explicit error remain distinct from last valid value")
        let speeds = stamps.series[.speed]!
        try check(speeds.count == 3 && speeds[0].packetIndex != speeds[1].packetIndex &&
                  stamps.packet(at: 2.7)?.utcMicroseconds == 72_000_000_000 && stamps.packet(at: 2.7)?.source == .logged,
                  "Equal elapsed and wall times with distinct exchange IDs; cursor never interpolates")
        try check(stamps.packet(at: 3.9)?.utcMicroseconds == nil && stamps.packet(at: 3.9)?.source == .simulated &&
                  stamps.packet(at: 4.1)?.utcMicroseconds == nil && stamps.packet(at: 4.1)?.source == .transportFinished &&
                  stamps.lastValid(.speed, at: 4)?.value == 33, "Keep measurements despite blank or invalid wall clock")
        try check(stamps.packet(at: 5)?.utcMicroseconds == -1 &&
                  stamps.packet(at: 5)?.formatted(in: .gmt)?.contains("23:59:59,999999 UTC") == true,
                  "Pre-epoch timestamp and explicit UTC")
        try check(stamps.packet(at: 6)?.utcMicroseconds == 0 && stamps.packet(at: 6)?.source.label == "Ошибка на Mac",
                  "Local failure before transmission and short timezone offset")
        try "elapsed_s,pid,value,status\n1,0C,2100,ok".write(to: file, atomically: true, encoding: .utf8)
        let relative = try TripData.load(file)
        try check(relative.reading(.rpm, at: 1) == 2100 && relative.dashboard.packet(at: 1)?.utcMicroseconds == nil &&
                  data.packet(at: 0.1)?.utcMicroseconds == nil, "Relative-only archive and arbitrary legacy date tokens")

        var series = DashboardSnapshot()
        for i in 0..<400 {
            let value: Double? = i % 5 == 0 ? nil : Double(i % 20 - 7)
            series.append(Sample(time: Double(i), value: value), to: .rpm)
        }
        series.append(Sample(time: 399, value: .nan), to: .rpm)
        for t in [-1, 0, 1, 62, 63, 64, 65, 127, 128, 399, 500] {
            let valid = series.series[.rpm]!.filter { $0.time <= Double(t) && $0.value != nil }
            let values = valid.compactMap(\.value)
            let indexed = series.stats(.rpm, through: Double(t))
            try check(indexed?.min == values.min() && indexed?.max == values.max() &&
                      series.lastValid(.rpm, at: Double(t))?.time == valid.last?.time, "Indexed extrema and last value at \(t)")
            if !values.isEmpty {
                try check(abs(indexed!.mean - values.reduce(0, +) / Double(values.count)) < 1e-10 &&
                          series.peak(.rpm, through: Double(t))?.time == valid.first { $0.value == values.max() }?.time,
                          "Indexed arithmetic mean and first peak at \(t)")
            }
        }
        try check(series.lastSample(.rpm, at: 399)?.value == nil && series.lastValid(.rpm, at: 399)?.value == 12,
                  "Most recent reading can be a gap at the same time")
        try check(series.samples(.rpm, from: 63, through: 65).map(\.time) == [63, 64, 65], "Window boundaries")

        var long = DashboardSnapshot()
        let retainedByView = long
        let start = ProcessInfo.processInfo.systemUptime
        for i in 0..<250_000 {
            long.append(Sample(time: Double(i) / 10, value: Double(i % 4000)), to: .rpm)
        }
        let loaded = ProcessInfo.processInfo.systemUptime
        var checksum: Double = 0
        for i in 0..<10_000 {
            let time = Double((i * 73) % 250_000) / 10
            checksum += retainedByView.stats(.rpm, through: time)!.mean
        }
        try check(checksum > 0 && retainedByView.revision == 250_000 && long.peak(.rpm)?.time == 399.9,
                  "250k samples, shared chart storage and cursor queries")
        let end = ProcessInfo.processInfo.systemUptime
        print(String(format: "Dashboard checks passed. 250000 appends %.3f s, 10000 cursor queries %.3f s.", loaded-start, end-loaded))
    }
}
