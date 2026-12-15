import Foundation

private enum EndCheck: Error { case finished, transportTimeout }
private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckFailure(message) }
}

private let fastCommand = "010C34104423"
// Synthetic three-frame reply of a warm engine at idle.
private let fastReply = "7E8 10 12 41 0C 0B B8 34 80 \r7E8 21 40 7F FF 10 01 2C 44 \r7E8 22 80 00 23 01 90 00 00 \r\r>"

@MainActor
private final class Fixture {
    var supported: Set<Int> = [0x0C, 0x34, 0x24, 0x10, 0x44, 0x23, 0x0D, 0x06]
    var speeds = [0, 24]
    var overrides: [String: String] = [:]
    var failAt: String?
    var commands: [String] = []
    var limit = 64

    func ask(_ cmd: String) throws -> String {
        commands.append(cmd)
        guard commands.count <= limit else { throw CheckFailure("Unexpected polling loop") }
        if cmd == failAt { throw EndCheck.transportTimeout }
        if let result = overrides[cmd] { return result }
        if cmd == "ATI" || cmd == "ATWS" { return "\(cmd)\rELM327 v1.5\r\r>" }
        if ["ATE0", "ATL0", "ATS1", "ATH1", "ATSP6", "ATCAF1", "ATSH7E0"].contains(cmd) {
            return "\(cmd)\rOK\r>"
        }
        if ["0100", "0120", "0140"].contains(cmd) {
            let base = Int(cmd.suffix(2), radix: 16)!
            var mask: UInt32 = supported.contains { $0 > base + 32 } ? 1 : 0
            for offset in 1...32 where supported.contains(base + offset) {
                mask |= UInt32(1) << (32 - offset)
            }
            let bytes = [24, 16, 8, 0].map { String(format: "%02X", (mask >> $0) & 255) }
            return "7E8 06 41 \(cmd.suffix(2)) " + bytes.joined(separator: " ") + "\r>"
        }
        if cmd == fastCommand { return fastReply }
        if cmd == "0600" { return "NO DATA\r>" }
        let data = [0x01:"81 07 65 04", 0x03:"02 00", 0x04:"20", 0x05:"87", 0x06:"70", 0x07:"70",
                    0x08:"90", 0x09:"78",
                    0x0C:"0B B8", 0x0E:"90", 0x0F:"42", 0x10:"01 2C", 0x11:"20", 0x13:"03", 0x15:"7F FF",
                    0x1C:"06", 0x1F:"01 68", 0x21:"00 32", 0x23:"01 90", 0x24:"80 00 00 00", 0x2E:"10",
                    0x30:"03", 0x31:"00 64", 0x33:"64", 0x34:"80 40 7F FF", 0x3C:"15 18",
                    0x41:"00 07 61 21", 0x42:"37 DC", 0x43:"01 FE", 0x44:"80 00", 0x45:"18", 0x46:"34",
                    0x47:"20", 0x49:"20", 0x4A:"20", 0x4C:"20", 0x56:"80", 0x5E:"00 32"]
        guard cmd.hasPrefix("01") else { throw CheckFailure("Unexpected command \(cmd)") }
        var payload = ["41"]
        var remaining = cmd.dropFirst(2)
        while !remaining.isEmpty {
            let key = remaining.prefix(2)
            guard let pid = Int(key, radix: 16), supported.contains(pid) else {
                throw CheckFailure("Requested undeclared PID \(key)")
            }
            payload.append(String(key))
            if pid == 0x0D {
                let speed = speeds.count > 1 ? speeds.removeFirst() : speeds[0]
                payload.append(String(format: "%02X", speed))
            } else if let bytes = data[pid] {
                payload += bytes.components(separatedBy: " ")
            } else { throw CheckFailure("Missing test value for \(key)") }
            remaining = remaining.dropFirst(2)
        }
        try check(payload.count <= 7, "Auxiliary response needs a second CAN frame: \(cmd)")
        return "7E8 " + String(format: "%02X ", payload.count) + payload.joined(separator: " ") + "\r>"
    }
}

@main
private enum LiveOBDChecks {
    @MainActor static func main() async throws {
        try frameBoundaries()
        try await stationaryThenMoving()
        try await stationaryGuard()
        try await coldStartGuard()
        try await fallback()
        try await groupRecovery()
        try await canFaults()
        try await extraPage()
        try await singlePIDSelection()
        try await extendedSelection()
        try await pendingResponses()
        try await terminalErrors()
        try await allAudiChannelsAndIndependentFallback()
        try await dualBankV8()
        print("LiveOBD checks passed")
    }

    @MainActor static func frameBoundaries() throws {
        try check(LiveOBD.payload(["7E8 03 41 05 87 00 00 00 00"]) == [0x41, 0x05, 0x87], "Padded single frame")
        for bad in [["7E8 04 41 0C 0B"], ["7E8 03 41 0D 00", "7E8 03 41 0D 00"], ["7E8 03 41 0D 0G"],
                    ["7E8 10 08 43 03 01 72 C1 00", "7E8 21 03 01", "7E8 22 00"],
                    ["7E8 10 08 43 03 01 72 C1 00", "7E8 21 03"]] {
            try check((try? LiveOBD.payload(bad)) == nil, "Accepted a damaged reply: \(bad)")
        }
    }

    @MainActor static func coldStartGuard() async throws {
        for missing in [0x0C, 0x05, 0x0D, -1] {
            let ecu = Fixture()
            ecu.supported = Set([0x0C, 0x05, 0x0D]).subtracting([missing])
            if missing == -1 { ecu.speeds = [12] }
            var ready = false, identified = false
            do {
                try await LiveOBD.run(profile: .thermostat, beforePolling: { _ in identified = true },
                                      onReady: { ready = true }, ask: ecu.ask) { _ in }
                throw CheckFailure("Accepted missing required sensor or moving start")
            } catch is OBDIssue {}
            try check(!ready && identified == (missing == 0x0C || missing == 0x05), "Unexpected cold start state")
        }
        let ecu = Fixture()
        ecu.supported = [0x0C, 0x05, 0x0D]
        var readings = [Int]()
        do {
            try await LiveOBD.run(profile: .thermostat, ask: ecu.ask) { packet in
                readings += packet.map(\.pid)
                if readings.count == 4 { throw EndCheck.finished }
            }
        } catch EndCheck.finished {}
        try check(readings == [0x0D, 0x0C, 0x05, 0x0D], "Cold start queried an undeclared sensor")
        ecu.speeds = [0]
        do {
            try await LiveOBD.run(profile: .thermostat, beforePolling: { _ in throw EndCheck.transportTimeout },
                                  ask: ecu.ask) { _ in }
            throw CheckFailure("Identification timeout swallowed")
        } catch EndCheck.transportTimeout {}
        try check(ecu.commands.last == "010D", "Polling resumed after identification timeout")
    }

    @MainActor static func stationaryThenMoving() async throws {
        let ecu = Fixture()
        var moving = false
        var ready = false
        do {
            try await LiveOBD.run(requireStationaryAtStart: true, onReady: { ready = true }, ask: ecu.ask) { packet in
                try check(ready || (packet.first?.pid == 0x0D && packet.first?.value == 0), "Data before start check")
                if packet.contains(where: { $0.pid == 0x0D && $0.value == 24 }) { moving = true }
                if packet.first?.pid == 0x0C {
                    try check(packet.map(\.pid) == [0x0C, 0x34, 0x10, 0x44, 0x23], "Group selection")
                    try check(packet[0].value == 750 && packet[1].value == Double(0x8040) / 32768,
                              "RPM or measured lambda")
                    try check(packet[2].value == 3 && packet[3].value == 1 && packet[4].value == 4000,
                              "MAF, requested lambda or rail pressure")
                    try check(packet[4].unit == "kPa" && packet[2].name == "maf", "CSV units")
                    if moving { throw EndCheck.finished }
                }
            }
        } catch EndCheck.finished {}
        try check(moving && ecu.commands.last == fastCommand, "Recording stopped as speed rose")
    }

    @MainActor static func allAudiChannelsAndIndependentFallback() async throws {
        let ecu = Fixture()
        ecu.limit = 350
        ecu.supported = [0x01,0x03,0x04,0x05,0x06,0x07,0x0C,0x0D,0x0E,0x0F,0x10,0x11,0x13,0x15,
                         0x1C,0x1F,0x21,0x23,0x2E,0x30,0x31,0x33,0x34,0x3C,0x41,0x42,0x43,0x44,
                         0x45,0x46,0x47,0x49,0x4A,0x4C,0x56]
        let failedGroup = "01060D07"
        ecu.overrides[failedGroup] = "7E8 05 41 06 64 0D 00\r>"
        var samples: [Int: [LiveReading]] = [:]
        var rounds = 0
        do {
            try await LiveOBD.run(ask: ecu.ask) { packet in
                if packet.first?.pid == 0x0C {
                    rounds += 1
                    if rounds == 110 { throw EndCheck.finished }
                }
                for reading in packet where reading.status == "ok" {
                    samples[reading.pid, default: []].append(reading)
                }
            }
        } catch EndCheck.finished {}
        try check(Set(samples.keys) == ecu.supported && samples[0x13]?.count == 1 && samples[0x1C]?.count == 1,
                  "Coverage of declared channels or static read-once")
        try check(samples[0x01]?.first?.value == 1 && samples[0x41]?.first?.value == Double(0x00076121)
                  && samples[0x43]?.first?.value == 200 && samples[0x15]?.first?.value == 0.635,
                  "MIL bit, readiness, absolute load or rear oxygen sensor")
        let converted: [Int: Double] = [0x05: 95, 0x0F: 26, 0x11: 3200.0 / 255, 0x1F: 360, 0x2E: 1600.0 / 255, 0x33: 100,
                                        0x3C: 500, 0x42: 14.3, 0x45: 2400.0 / 255, 0x46: 12, 0x47: 3200.0 / 255,
                                        0x49: 3200.0 / 255, 0x4A: 3200.0 / 255, 0x4C: 3200.0 / 255]
        for (pid, value) in converted {
            let measured = samples[pid]?.first?.value ?? .nan
            try check(abs(measured - value) < 1e-9, "PID \(String(pid, radix: 16)): \(measured) instead of \(value)")
        }
        try check(ecu.commands.filter { $0 == failedGroup }.count == 1
                  && ecu.commands.filter { $0 == "0111050E" }.count > 2
                  && ecu.commands.contains("0106") && ecu.commands.contains("0107"),
                  "One partial response disabled another group or permanently lost a channel")
        let groups = ecu.commands.indices.filter { ecu.commands[$0] == fastCommand }
        try check(groups.count == 110 && zip(groups, groups.dropFirst()).allSatisfy { $1 - $0 <= 2 },
                  "More than one auxiliary transaction between fast packets")
        try check(groups.count > 1 && zip(groups, groups.dropFirst()).contains { $1 - $0 == 1 },
                  "Missing fast-only rounds")
        try check(ecu.commands.filter { $0 == "0600" }.count == 1, "Repeated unsupported Mode 06 discovery")
    }

    @MainActor static func dualBankV8() async throws {
        let ecu = Fixture()
        ecu.supported = [0x05, 0x06, 0x07, 0x08, 0x09, 0x0C, 0x0D]
        ecu.speeds = [0]
        ecu.limit = 650
        for page in stride(from: 0, to: 0xA0, by: 0x20) {
            let hex = String(format: "%02X", page)
            ecu.overrides["06" + hex] = "7E8 06 46 " + hex + " 00 00 00 01\r>"
        }
        ecu.overrides["06A0"] = "7E8 06 46 A0 7F 80 00 00\r>"
        for cylinder in 1...8 {
            let mid = String(format: "%02X", 0xA1 + cylinder)
            let count = String(format: "%02X", cylinder - 1)
            ecu.overrides["06" + mid] = "7E8 10 0A 46 \(mid) 0C 24 00 \(count)\r7E8 21 00 00 FF FF\r>"
        }
        var readings = [Int: LiveReading]()
        do {
            try await LiveOBD.run(requireStationaryAtStart: true, ask: ecu.ask) { packet in
                for reading in packet {
                    try check(reading.status == "ok", "Invalid V8 fixture reply")
                    readings[reading.pid] = reading
                }
                if readings[0x06A9] != nil { throw EndCheck.finished }
            }
        } catch EndCheck.finished {}
        try check(ecu.commands.contains("0106080D") && ecu.commands.contains("01070905"),
                  "Bank pairs should share an auxiliary packet")
        try check(readings[0x06]?.value == -12.5 && readings[0x07]?.value == -12.5 &&
                  readings[0x08]?.value == 12.5 && readings[0x09]?.value == -6.25,
                  "Independent signed fuel trims on each bank")
        for cylinder in 1...8 {
            let reading = readings[0x06A1 + cylinder]
            try check(reading?.name == "misfires_cycle_cyl_\(cylinder)" && reading?.value == Double(cylinder - 1),
                      "Incorrect cylinder or cycle counter")
        }
    }

    @MainActor static func stationaryGuard() async throws {
        for badSpeed in ["7E8 03 41 0D 34\r>", "7E9 03 41 0D 00\r>", "NO DATA\r>", "unsupported"] {
            let ecu = Fixture()
            if badSpeed == "unsupported" { ecu.supported.remove(0x0D) }
            else { ecu.overrides["010D"] = badSpeed }
            var packets: [LiveReading] = []
            var ready = false
            do {
                try await LiveOBD.run(requireStationaryAtStart: true, onReady: { ready = true }, ask: ecu.ask) {
                    packets += $0
                    if packets.count > 1 { throw CheckFailure("Polling after stationary guard failed") }
                }
                throw CheckFailure("Accepted bad speed")
            } catch let error as CheckFailure { throw error }
            catch {}
            if badSpeed == "NO DATA\r>" {
                try check(packets.first?.status.contains("NO DATA") == true, "Adapter error lost in CSV status")
            }
            try check(!ready && ecu.commands.last == (badSpeed == "unsupported" ? "0140" : "010D"),
                      "Sent a command after unconfirmed stationarity")
        }
    }

    @MainActor static func fallback() async throws {
        for malformed in [
            "NO DATA\r>", fastReply.replacingOccurrences(of: "7E8 22", with: "7E8 23"),
            fastReply.replacingOccurrences(of: "7E8 21", with: "7E9 21"),
            "7E8 04 41 0C 00 04\r>", "7E8 07 41 0C 00 04 0C 00 04\r>",
        ] {
            let ecu = Fixture()
            ecu.overrides[fastCommand] = malformed
            var rejected = false
            do {
                try await LiveOBD.run(ask: ecu.ask) { packet in
                    if packet.count > 1 { rejected = packet.allSatisfy { $0.value == nil && $0.status != "ok" } }
                    if packet.first?.pid == 0x23 && packet.count == 1 {
                        try check(packet[0].value == 4000, "Individual recovery after bad group")
                        throw EndCheck.finished
                    }
                }
            } catch EndCheck.finished {}
            try check(rejected && Array(ecu.commands.suffix(5)) == ["010C", "0134", "0110", "0144", "0123"],
                      "Invalid group passed or sequential fallback failed")
        }
    }

    @MainActor static func groupRecovery() async throws {
        let noData = "NO DATA\r>"
        let partial = "7E8 04 41 0C 0B B8\r>"
        func run(_ failure: String, speeds: [Int] = [0], failureAt: Int = 2,
                 secondFailure: Int? = nil, badSingle: String? = nil) async throws -> [String] {
            let ecu = Fixture()
            ecu.limit = 120
            ecu.speeds = speeds
            var groups = 0, singles = 0
            do {
                try await LiveOBD.run(ask: { command in
                    let normal = try ecu.ask(command)
                    if command == fastCommand {
                        groups += 1
                        if groups == failureAt || groups == secondFailure { return failure }
                    }
                    if command == badSingle && singles >= 3 { return noData }
                    return normal
                }) { packet in
                    if packet.count == 5 {
                        if groups == failureAt || groups == secondFailure {
                            try check(packet.allSatisfy { $0.value == nil && $0.status != "ok" },
                                      "Failed fast group created measurements")
                        }
                        if groups == 5 { throw EndCheck.finished }
                    }
                    if packet.count == 1, packet.first?.pid == 0x23 {
                        singles += 1
                        if singles == 11 { throw EndCheck.finished }
                    }
                }
            } catch EndCheck.finished {}
            return ecu.commands
        }

        let single = ["010C", "0134", "0110", "0144", "0123"]
        for reply in [noData, partial] {
            let commands = try await run(reply)
            let probes = commands.indices.filter { commands[$0] == fastCommand }
            try check(probes.count == 5, "Proven group was not restored")
            // A regular zero speed after two rounds is too early. The next one
            // follows the fourth round, with no speed probe added in between.
            let expected = single + ["0124"] + single + ["01060D"] + single + single + ["01060D"]
            try check(Array(commands[(probes[1] + 1)..<probes[2]]) == expected,
                      "Missing single cycle, premature retry or extra speed probe")
            try check(try await run(reply, failureAt: 1).filter { $0 == fastCommand }.count == 1,
                      "Retried a group that never worked")
            let earlier = try await run(reply, failureAt: 3)
            let attempts = earlier.indices.filter { earlier[$0] == fastCommand }
            let afterThree = single + ["01060D"] + single + single + ["01060D"]
            try check(attempts.count == 5 && Array(earlier[(attempts[2] + 1)..<attempts[3]]) == afterThree,
                      "Missed regular stationary speed right after the third complete single cycle")
            for attempt in [3, 4] {
                try check(try await run(reply, secondFailure: attempt).filter { $0 == fastCommand }.count == attempt,
                          "More than one recovery attempt per session")
            }
        }
        for reply in ["?", "7E8 03 7F 01 12", "7E8 01 41", "7E9 04 41 0C 0B B8",
                      "7E8 04 41 0C 0B", "7E8 03 41 0C 0B", "7E8 03 41 0D 00",
                      "7E8 07 41 0C 0B B8 0C 0B B8", "7E8 10 12 41 0C 0B B8 34 80"] {
            try check(try await run(reply + "\r>").filter { $0 == fastCommand }.count == 2,
                      "Retried malformed, negative or unrelated response: \(reply)")
        }
        try check(try await run(noData, speeds: [0, 0, 0, 24]).filter { $0 == fastCommand }.count == 2,
                  "Recovered while moving using an earlier zero speed")
        for bad in ["01060D", "0110"] {
            try check(try await run(noData, badSingle: bad).filter { $0 == fastCommand }.count == 2,
                      "Recovered after failed speed or single reading")
        }
        for failure in [nil, "NO DATA", "7E8 03 7F 01 78\r>"] as [String?] {
            let ecu = Fixture()
            ecu.speeds = [0]
            do {
                try await LiveOBD.run(ask: ecu.ask) { packet in
                    if packet.count == 5 {
                        if let failure { ecu.overrides[fastCommand] = failure } else { ecu.failAt = fastCommand }
                    }
                }
                throw CheckFailure("Terminal failure after a proven group did not stop polling")
            } catch EndCheck.transportTimeout {} catch is OBDIssue {}
            try check(ecu.commands.last == fastCommand && ecu.commands.filter { $0 == fastCommand }.count == 2,
                      "Sent a request after a terminal failure")
        }
    }

    @MainActor static func canFaults() async throws {
        var pacing = CANPacing()
        for delay in [0.043, 0.079, 0.127, 0.223, 0.223] {
            try check(pacing.delay(afterCANError: true) == delay, "Wrong CAN fault delay")
            for _ in 0..<3 { try check(pacing.delay(afterCANError: false) == 0, "Held back valid replies") }
        }
        for _ in 0..<9 { _ = pacing.delay(afterCANError: false) }
        try check(!pacing.recentFault, "Did not return to normal cadence")

        for burst in [false, true] {
            let ecu = Fixture()
            ecu.speeds = [0, 29, 29, 29, 0]
            var groups = 0, faults = 0
            do {
                try await LiveOBD.run(ask: { command in
                    let result = try ecu.ask(command)
                    guard command == fastCommand else { return result }
                    groups += 1
                    if groups == 2 || (burst && groups == 3) { return "CAN ERROR\r\r>" }
                    return result
                }) { packet in
                    if packet.first?.status == "CAN ERROR" {
                        faults += 1
                        try check(packet.count == 5 && packet.allSatisfy { $0.value == nil }, "False CAN reading")
                    }
                    if groups == 4 { throw EndCheck.finished }
                }
            } catch EndCheck.finished {}
            try check(faults == (burst ? 2 : 1), "Dropped CAN status or retried a failed request")
            if burst {
                try check(ecu.commands.filter { $0 == "010C" }.count >= 3 &&
                          ecu.commands.suffix(2) == ["01060D", fastCommand], "Recovered without a fresh stop")
            } else {
                try check(!ecu.commands.contains("010C"), "Isolated CAN error permanently broke a proven group")
            }
        }
        let ecu = Fixture()
        ecu.speeds = [0]
        var bad = 0
        do {
            try await LiveOBD.run(ask: { cmd in
                let result = try ecu.ask(cmd)
                if ecu.commands.filter({ $0 == fastCommand }).count > 1 { return "CAN ERROR\r>" }
                return result
            }) { rows in if rows[0].status == "CAN ERROR" { bad += 1 } }
            throw CheckFailure("CAN failures were unbounded")
        } catch is OBDIssue {}
        try check(bad == 3, "Did not stop after three consecutive failures")
    }

    @MainActor static func extraPage() async throws {
        for torque in [false, true] {
            let ecu = Fixture()
            ecu.supported = [0x0C, 0x0D, 0x44, 0x60]
            ecu.limit = 100
            ecu.speeds = [17]
            ecu.overrides["0160"] = torque ? "7E8 06 41 60 E0 00 00 00\r>" : "NO DATA\r>"
            ecu.overrides["0161"] = "7E8 03 41 61 74\r>"
            ecu.overrides["0162"] = "7E8 03 41 62 7D\r>"
            ecu.overrides["0163"] = "7E8 04 41 63 02 6C\r>"
            var samples: [Int: [Double]] = [:]
            do {
                try await LiveOBD.run(ask: ecu.ask) { values in
                    for row in values {
                        guard let value = row.value else { throw CheckFailure(row.status) }
                        samples[row.pid, default: []].append(value)
                    }
                    if samples[0x0C]?.count == 21 { throw EndCheck.finished }
                }
            } catch EndCheck.finished {}
            try check(ecu.commands.filter { $0 == "0160" }.count == 1, "Missing or repeated optional bitmap")
            if torque {
                try check(samples[0x61]?.first == -9 && samples[0x62]?.first == 0 && samples[0x63] == [620],
                          "Torque percent, signed offset or reference torque")
            } else {
                try check(!ecu.commands.contains(where: { ["0161", "0162", "0163"].contains($0) }),
                          "Read a PID without an affirmative bitmap")
            }
        }
        let evap = LiveOBD.channels.first { $0.pid == 0x32 }!
        for (bytes, result) in [([UInt8(0x80), 0], -8192.0), ([0xFF, 0xFF], -0.25), ([0x7F, 0xFF], 8191.75)] {
            try check(try evap.value(bytes[...]) == result, "Invalid signed EVAP decode")
        }
        do {
            _ = try evap.value([0xFF])
            throw CheckFailure("Accepted truncated EVAP")
        } catch is OBDIssue {}
    }

    @MainActor static func singlePIDSelection() async throws {
        let ecu = Fixture()
        ecu.supported = [0x0C, 0x0D, 0x24, 0x5E]
        ecu.speeds = [42]
        var samples: [LiveReading] = []
        do {
            try await LiveOBD.run(ask: ecu.ask) { packet in
                samples += packet
                if packet.first?.pid == 0x5E { throw EndCheck.finished }
            }
        } catch EndCheck.finished {}
        try check(samples.map(\.pid) == [0x0D, 0x0C, 0x24, 0x5E] && samples.last?.value == 2.5,
                  "Nonstationary start, measured lambda fallback or direct fuel rate")
        try check(ecu.commands.allSatisfy { $0.hasPrefix("AT") || $0.count == 4 }, "Probed group in motion")
    }

    @MainActor static func extendedSelection() async throws {
        for both in [false, true] {
            let ecu = Fixture()
            ecu.supported = [0x0C, 0x0D, 0x24, 0x59, 0x44]
            if both { ecu.supported.formUnion([0x23, 0x34]) }
            ecu.overrides["0159"] = "7E8 04 41 59 01 F4\r>"
            var samples: [LiveReading] = []
            do {
                try await LiveOBD.run(profile: .extended, requireStationaryAtStart: true, ask: ecu.ask) { packet in
                    samples += packet
                    if samples.count == 6 { throw EndCheck.finished }
                }
            } catch EndCheck.finished {}
            let expected = both ? [0x0D, 0x0C, 0x23, 0x34, 0x44, 0x0C] : [0x0D, 0x0C, 0x59, 0x24, 0x44, 0x0C]
            try check(samples.map(\.pid) == expected && samples.allSatisfy { $0.status == "ok" },
                      "Wrong extended profile fallback or duplicate channel")
            try check(samples[2].unit == (both ? "kPa" : "kPa_abs") && samples[2].value == (both ? 4000 : 5000),
                      "Rail pressure reference changed")
        }
    }

    @MainActor static func pendingResponses() async throws {
        let pending = "7E8 03 7F 01 78 00 00 00 00"
        let final = try LiveOBD.responseLines(fastReply)
        try check(try LiveOBD.finalResponse([pending, pending] + final, service: 1) == final,
                  "Valid multi-frame response after NRC 78 was lost")
        let negative = ["7E8 03 7F 01 12"]
        try check(try LiveOBD.finalResponse([pending] + negative, service: 1) == negative,
                  "Final negative response after NRC 78 was lost")
        for (command, response) in [
            ("0100", pending), (fastCommand, pending),
            (fastCommand, pending + "\r7E9 04 41 0C 0B B8"),
            (fastCommand, pending + "\r7E8 03 7F 06 12"),
            (fastCommand, pending + "\r7E8 10 12 41 0C 0B B8 34 80"),
            ("0600", "7E8 03 7F 06 78"),
        ] {
            let ecu = Fixture()
            ecu.limit = 100
            ecu.overrides[command] = response + "\r>"
            do {
                try await LiveOBD.run(requireStationaryAtStart: true, ask: ecu.ask) { _ in }
                throw CheckFailure("Unresolved NRC 78 did not stop polling")
            } catch is OBDIssue {}
            try check(ecu.commands.last == command && ecu.commands.filter { $0 == command }.count == 1,
                      "Another command followed the pending response")
        }
        let ecu = Fixture()
        ecu.overrides[fastCommand] = pending + "\r" + fastReply
        do {
            try await LiveOBD.run(requireStationaryAtStart: true, ask: ecu.ask) { packet in
                if packet.first?.pid == 0x0C {
                    try check(packet.count == 5 && packet.first?.value == 750, "Pending caused a false fallback")
                    throw EndCheck.finished
                }
            }
        } catch EndCheck.finished {}
    }

    @MainActor static func terminalErrors() async throws {
        for boundary in [nil, "7E8 03 41 0D 00", "NO DATA\r>NO DATA\r>"] as [String?] {
            let ecu = Fixture()
            if let boundary { ecu.overrides[fastCommand] = boundary } else { ecu.failAt = fastCommand }
            do {
                try await LiveOBD.run(ask: ecu.ask) { _ in }
                throw CheckFailure("Continued after transport error")
            } catch let error as CheckFailure { throw error }
            catch {}
            try check(ecu.commands.last == fastCommand, "Retried or sent commands after broken transport")
        }
        for command in ["01060D", "0600"] {
            let ecu = Fixture()
            ecu.limit = 100
            ecu.failAt = command
            do {
                try await LiveOBD.run(ask: ecu.ask) { _ in }
                throw CheckFailure("Auxiliary transport timeout ignored")
            } catch EndCheck.transportTimeout {}
            try check(ecu.commands.last == command, "Commands followed auxiliary or Mode 06 timeout")
        }
        let bad = Fixture()
        bad.speeds = [52]
        for cmd in ["010C", "0134", "0110"] { bad.overrides[cmd] = "7E9 04 41 0C 00 00\r>" }
        var errors = 0
        do {
            try await LiveOBD.run(ask: bad.ask) { packet in
                if packet.first?.status != "ok" { errors += 1 }
                if bad.commands.count > 17 { throw CheckFailure("Unbounded errors") }
            }
        } catch let error as CheckFailure { throw error }
        catch {}
        try check(errors == 3 && bad.commands.last == "0110", "Three successive failures")

        let cancelled = Fixture()
        let task = Task { @MainActor in
            try await LiveOBD.run(ask: cancelled.ask) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        do { try await task.value; throw CheckFailure("Cancellation was swallowed") }
        catch is CancellationError {}
        try check(cancelled.commands.last == "010D", "Sent a command after cancellation")
    }
}
