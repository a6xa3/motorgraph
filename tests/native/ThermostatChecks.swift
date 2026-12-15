import Foundation

@main
private enum ThermostatChecks {
    static func main() {
        let ect = DashChannel.from(pid: 0x05)!
        let iat = DashChannel.from(pid: 0x0F)!
        let air = DashChannel.from(pid: 0x46)!
        func analyze(_ samples: DashboardSnapshot) -> ThermostatAnalysis {
            let result = ThermostatAnalysis(snapshot: samples, vehicle: .escalade)
            precondition(JSONSerialization.isValidJSONObject(result.report))
            return result
        }
        func initial(_ temperature: Double? = -6, intake: Double? = -7,
                     ambient: Double? = -7, speed: Double? = 0) -> DashboardSnapshot {
            var log = DashboardSnapshot()
            log.append(Sample(time: 0, value: 0), to: .rpm)
            log.append(Sample(time: 0, value: speed), to: .speed)
            log.append(Sample(time: 0, value: temperature), to: ect)
            if let intake { log.append(Sample(time: 0, value: intake), to: iat) }
            if let ambient { log.append(Sample(time: 0, value: ambient), to: air) }
            return log
        }
        let empty = DashboardSnapshot()
        precondition(analyze(empty).start == .waiting)
        empty.setSupportedMode01([0x05])
        precondition(analyze(empty).start == .noRPM)
        empty.setSupportedMode01([0x0C])
        precondition(analyze(empty).start == .noCoolant)
        precondition(analyze(initial(speed: nil)).start == .noStop)
        precondition(analyze(initial(speed: 1)).start == .noStop)
        precondition(analyze(initial(nil)).start == .noCoolant)
        precondition(analyze(initial(0, intake: nil)).start == .ready)
        precondition(analyze(initial(0, ambient: nil)).initialCoolant == 0)
        precondition(analyze(initial(intake: nil, ambient: nil)).start == .noAir)
        precondition(analyze(initial(30)).start == .mismatch)
        precondition(analyze(initial(intake: 5)).start == .mismatch)
        precondition(analyze(initial(62)).start == .warm)

        var partialAir = initial(ambient: nil)
        partialAir.setSupportedMode01([0x0C, 0x05, 0x0D, 0x0F, 0x46])
        precondition(analyze(partialAir).start == .awaitingAir)
        partialAir.append(Sample(time: 1, value: -7), to: air)
        precondition(analyze(partialAir).start == .ready)
        partialAir.append(Sample(time: 2, value: nil), to: air)
        precondition(analyze(partialAir).ambient == nil)
        partialAir.append(Sample(time: 2, value: nil), to: iat)
        precondition(analyze(partialAir).start == .noAir)
        partialAir.append(Sample(time: 2, value: nil), to: ect)
        partialAir.append(Sample(time: 3, value: 800), to: .rpm)
        partialAir.append(Sample(time: 3, value: 10), to: ect)
        precondition(analyze(partialAir).start == .noCoolant && analyze(partialAir).initialCoolant == nil)
        var failedRPM = initial()
        failedRPM.append(Sample(time: 1, value: nil), to: .rpm)
        failedRPM.append(Sample(time: 2, value: 750), to: .rpm)
        precondition(analyze(failedRPM).start == .gap)

        var cold = initial()
        let pending = analyze(cold)
        precondition(pending.start == .ready && pending.startTime == nil && pending.elapsed == nil)
        cold.append(Sample(time: 1, value: 240), to: .rpm)
        cold.append(Sample(time: 1, value: 15), to: iat)
        precondition(analyze(cold).start == .cranking)
        // All timestamps are monotonic seconds on Mac. The engine runtime
        // PID must never override the observed transition.
        cold.append(Sample(time: 2, value: 600), to: DashChannel.from(pid: 0x1F)!)
        for seconds in stride(from: 0, through: 240, by: 5) {
            let time = Double(seconds) + 2
            cold.append(Sample(time: time, value: 800), to: .rpm)
            cold.append(Sample(time: time, value: seconds >= 120 ? 50 : 0), to: .speed)
            cold.append(Sample(time: time, value: min(94, Double(seconds) - 6)), to: ect)
        }
        let measured = analyze(cold)
        precondition(measured.running && measured.start == .ready && measured.startTime == 2)
        precondition(measured.initialCoolant == -6 && measured.intake == -7 && measured.ambient == -7)
        precondition(measured.elapsed == 240 && measured.peak == 94 && measured.rate == 25)
        precondition(measured.recent == 94...94 && measured.moving == 94...94)
        precondition(measured.milestones == [40: 50, 60: 70, 70: 80, 80: 90, 90: 100])
        precondition(measured.crossings[70]?.time == 82 && measured.crossings[70]?.value == 74)
        precondition(measured.observed == DashWindow(start: 2, end: 242))
        precondition(measured.report["peak_coolant_c"] as? Double == 94)
        precondition(!measured.interrupted && !measured.stale)
        cold.append(Sample(time: 243, value: 0), to: .rpm)
        cold.append(Sample(time: 243, value: 99), to: ect)
        cold.append(Sample(time: 245, value: 900), to: .rpm)
        cold.append(Sample(time: 245, value: 101), to: ect)
        let ended = analyze(cold)
        precondition(ended.stopped && !ended.running && ended.elapsed == 241 && ended.peak == 94)
        precondition(ended.curve.last?.time == 242 && ended.observed?.end == 243)

        var archive = DashboardSnapshot()
        archive.append(Sample(time: 10, value: 750), to: .rpm)
        archive.append(Sample(time: 11, value: 72), to: ect)
        let partial = analyze(archive)
        precondition(partial.start == .inProgress && partial.startTime == nil && partial.lastCoolant == 72)
        precondition(partial.milestones.isEmpty && partial.report["initial_coolant_c"] == nil)
        var lost = initial()
        lost.append(Sample(time: 11, value: 850), to: .rpm)
        precondition(analyze(lost).start == .gap && analyze(lost).startTime == nil)
        var gap = initial()
        gap.append(Sample(time: 1, value: 850), to: .rpm)
        gap.append(Sample(time: 1, value: 30), to: ect)
        gap.append(Sample(time: 2, value: nil), to: ect)
        gap.append(Sample(time: 3, value: 42), to: ect)
        gap.append(Sample(time: 19, value: 65), to: ect) // RPM is stale
        precondition(analyze(gap).peak == 42 && analyze(gap).stale)
        gap.append(Sample(time: 20, value: 900), to: .rpm)
        gap.append(Sample(time: 20, value: 69), to: ect)
        gap.append(Sample(time: 21, value: 70), to: ect)
        let resumed = analyze(gap)
        precondition(resumed.interrupted && !resumed.stale && resumed.milestones == [70: 20])
        precondition(resumed.moving == nil && resumed.recent == nil)

        var demo = initial()
        for t in stride(from: 1.0, through: 61, by: 5) {
            demo.notePacket(at: t, utcMicroseconds: nil, source: "simulated")
            demo.append(Sample(time: t, value: 800), to: .rpm)
            demo.append(Sample(time: t, value: t), to: ect)
        }
        precondition(analyze(demo).simulated && analyze(demo).rate == nil)
        print("Термостат: холодный запуск, частичный архив, пропуски, остановка, симуляция и JSON прошли проверку.")
    }
}
