import Foundation

/// Local ELM/ISO-TP fixtures. No BLE object or vehicle state is shared with this transport.
@MainActor
final class SimulatedTransport {
    var onExchange: ((String, String, String?, OBDExchangeTime) -> Void)?
    let deviceIdentifier: UUID? = nil
    var gate = CommandGate()
    private let vehicle: TripVehicle
    private let engineOff: Bool
    private let driving: Bool
    private let coldStart: Bool
    private var connected = false
    private var spaces = true
    private var raw = false
    private var header = 0x7DF
    private var filter = 0x7E8
    private var mask = 0x7F8
    private var cleared = false
    private var rpmSamples = 0
    // Cold-start fixtures get three complete ignition-on readings before the
    // first running sample. Sensor and calibration queries do not advance it.
    private var running: Bool { !engineOff && (!coldStart || rpmSamples >= 4) }

    init(vehicle: TripVehicle = .audiQ3, engineOff: Bool = false, driving: Bool = false,
         coldStart: Bool = false) {
        self.vehicle = vehicle
        self.engineOff = engineOff
        self.driving = driving
        self.coldStart = coldStart
    }

    func connect() async throws {
        try Task.checkCancellation()
        connected = true
    }

    func close() { connected = false }

    func ask(_ command: String) async throws -> String {
        try Task.checkCancellation()
        try gate.check(command)
        guard connected else { throw Issue.disconnected }
        let sent = HostInstant.now()
        do {
            // Give the UI and cancellation a scheduling point. These are elapsed
            // times on this Mac, not an estimate of vehicle or Bluetooth latency.
            try await Task.sleep(for: .milliseconds(5))
            try Task.checkCancellation()
            guard connected else { throw Issue.disconnected }
            let response = reply(command) + "\r>"
            let received = HostInstant.now()
            onExchange?(command, response, nil, OBDExchangeTime(sent: sent, firstByte: received,
                                                                received: received, finished: .now()))
            return response
        } catch {
            onExchange?(command, "", error.localizedDescription,
                        OBDExchangeTime(sent: sent, firstByte: nil, received: nil, finished: .now()))
            throw error
        }
    }

    private func adapter(_ command: String) -> String {
        switch command {
        case "ATI": return "ELM327 v1.5"
        case "ATWS":
            spaces = true
            raw = false
            header = 0x7DF
            filter = 0x7E8
            mask = 0x7F8
            return "ELM327 v1.5"
        case "ATS0": spaces = false
        case "ATS1": spaces = true
        case "ATCAF0": raw = true
        case "ATE0", "ATL0", "ATH1", "ATSP6", "ATCAF1", "ATAL", "ATAT0", "ATAT1", "ATFCSD30000A", "ATFCSM0", "ATFCSM1",
             "ATPBC001", "ATTPB", "ATBI", "ATCFC0", "ATD0": break
        default:
            if command.hasPrefix("ATST"), command.count == 6, UInt8(command.suffix(2), radix: 16) != nil { return "OK" }
            let setting = command.dropLast(3)
            guard let address = Int(command.suffix(3), radix: 16), address <= 0x7FF else { return "?" }
            switch setting {
            case "ATSH": header = address
            case "ATFCSH": break
            case "ATCRA":
                filter = address
                mask = 0x7FF
            case "ATCF": filter = address
            case "ATCM": mask = address
            default: return "?"
            }
        }
        return "OK"
    }

    private func reply(_ command: String) -> String {
        let parts = command.uppercased().split(separator: " ")
        guard let query = parts.first else { return "?" }
        if query.hasPrefix("AT") { return adapter(String(query)) }
        guard parts.count <= 2 else { return "?" }
        var limit: Int?
        if parts.count == 2 {
            guard parts[1].count == 1, let hint = Int(parts[1], radix: 16), hint > 0 else { return "?" }
            limit = hint
        }
        var bytes: [UInt8] = []
        var remaining = query[...]
        while !remaining.isEmpty {
            guard remaining.count >= 2, let byte = UInt8(remaining.prefix(2), radix: 16) else { return "?" }
            bytes.append(byte)
            remaining = remaining.dropFirst(2)
        }
        var frames: [String] = []
        func append(_ payloads: [[UInt8]], from source: Int) {
            guard source & mask == filter & mask else { return }
            for payload in payloads {
                for frame in Self.frames(payload) {
                    let fields = [String(format: "%03X", source)] + frame.map { String(format: "%02X", $0) }
                    frames.append(fields.joined(separator: spaces ? " " : ""))
                }
            }
        }
        for (source, frame) in raw ? (vehicle == .escalade ? gmFrames(bytes) : channelFrames(bytes)) : [] where source & mask == filter & mask {
            frames.append(([String(format: "%03X", source)] + frame.map { String(format: "%02X", $0) }).joined(separator: " "))
        }
        if raw { return frames.isEmpty ? "NO DATA" : frames.joined(separator: "\r") }
        for (source, payload) in factoryReplies(bytes) { append([payload], from: source) }
        if header == 0x7E1 || header == 0x7DF { append(transmission(bytes), from: 0x7E9) }
        if header == 0x7E0 || header == 0x7DF { append(engine(bytes), from: 0x7E8) }
        guard !frames.isEmpty else { return "NO DATA" }
        return frames.prefix(limit ?? frames.count).joined(separator: "\r")
    }

    /// Invented contents of the modules that do not speak OBD-II.
    private func factoryReplies(_ request: [UInt8]) -> [(Int, [UInt8])] {
        let addresses: [Int: UInt8] = [0x241: 0x40, 0x243: 0x28, 0x24C: 0x60, 0x7E0: 0x11, 0x7E2: 0x18]
        switch (vehicle, header, request) {
        case (.escalade, _, [0x1A, 0xB0]): return addresses[header].map { [(header >= 0x700 ? header + 8 : header + 0x400, [0x5A, 0xB0, $0])] } ?? []
        case (.escalade, 0x7E0, [0x22, 0x19, 0x40]): return [(0x7E8, [0x62, 0x19, 0x40, 0x78])]
        case (.escalade, 0x7E0, [0x22, 0x11, 0x54]): return [(0x7E8, [0x62, 0x11, 0x54, 0x82])]
        case (.escalade, 0x241, let query) where query.starts(with: [0x22, 0x50]):
            return [(0x641, [0x62, 0x50, query[2], 0x0E, 0x9C])]
        case (.audiQ3, 0x7E1, [0x19, 2, 0xFF]): return [(0x7E9, [0x59, 2, 0xFF, 0, 0x29, 0xAC, 0x28])]
        case (.audiQ3, 0x714, [0x19, 2, 0xFF]): return [(0x77E, [0x59, 2, 0x99, 0xC1, 0x00, 0, 0x10, 0x90, 0x01, 0, 0x10])]
        case (.audiQ3, 0x70A, [0x19, 2, 0xFF]): return [(0x774, [0x59, 2, 0x19, 0xC1, 0x40, 0, 0x08, 0x90, 0x02, 0, 0x10])]
        default: return []
        }
    }

    private func gmFrames(_ frame: [UInt8]) -> [(Int, [UInt8])] {
        let replies = [0x241: 0x641, 0x243: 0x643, 0x24C: 0x64C, 0x7E0: 0x7E8, 0x7E2: 0x7EA]
        guard let reply = replies[header], frame.starts(with: [3, 0xA9, 0x81, 0x5A]) else { return [] }
        let codes: [[UInt8]] = header == 0x241 ? [[0xC1, 0x40, 0, 0x12]] : header == 0x243 ? [[0x40, 0x35, 0x5A, 0x10]] : []
        return (codes + [[0, 0, 0, 0]]).map { (0x500 | reply & 0xFF, [0x81] + $0 + [0, 0, 0]) }
    }

    /// The body module of the Q3 behind TP 2.0, with an invented coding.
    private func channelFrames(_ frame: [UInt8]) -> [(Int, [UInt8])] {
        switch (header, frame) {
        case (0x200, [0x20, 0xC0, 0, 0x10, 0, 3, 1]): return [(0x220, [0, 0xD0, 0, 3, 0x38, 3, 1])]
        case (0x338, [0xA0, 0x0F, 0x8A, 0xFF, 0x4A, 0xFF]): return [(0x300, [0xA1, 0x0F, 0x8A, 0xFF, 0x4A, 0xFF])]
        case (0x338, [0x10, 0, 4, 0x18, 2, 0xFF, 0]): return [(0x300, [0xB1]), (0x300, [0x10, 0, 2, 0x58, 0])]
        case (0x338, [0x11, 0, 3, 0x22, 6, 0]):
            return [(0x300, [0xB2]), (0x300, [0x21, 0, 33, 0x62, 6, 0, 6, 0]), (0x300, [0x22, 0, 0, 0, 0, 0, 0, 0]),
                    (0x300, [0x23, 0, 0, 0, 0, 0, 0x80, 0]), (0x300, [0x24, 0, 0, 0, 0, 0, 0, 0]), (0x300, [0x15, 0, 0, 0, 0, 0, 0, 0])]
        default: return []
        }
    }

    private static func frames(_ payload: [UInt8]) -> [[UInt8]] {
        if payload.count <= 7 { return [[UInt8(payload.count)] + payload] }
        var result = [[0x10 | UInt8(payload.count >> 8), UInt8(truncatingIfNeeded: payload.count)] + payload.prefix(6)]
        for (index, offset) in stride(from: 6, to: payload.count, by: 7).enumerated() {
            result.append([0x20 | UInt8((index + 1) & 0x0F)] + payload[offset...].prefix(7))
        }
        return result
    }

    private static func bitmap(_ ids: Set<UInt8>, base: UInt8) -> [UInt8] {
        var mask: UInt32 = 0
        for pid in ids {
            let delta = Int(pid) - Int(base)
            if (1...32).contains(delta) { mask |= 1 << (32 - delta) }
        }
        return [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: mask >> $0) }
    }

    private static func mode01(_ request: [UInt8], values: [UInt8: [UInt8]]) -> [[UInt8]] {
        guard request.count >= 2 else { return [] }
        let base = request[1]
        if request.count == 2, base.isMultiple(of: 32) {
            var ids = Set(values.keys)
            if let highest = ids.max(), highest > 32 {
                for page in stride(from: 32, to: Int(highest), by: 32) { ids.insert(UInt8(page)) }
            }
            if base != 0 && !ids.contains(base) { return [] }
            return [[0x41, base] + bitmap(ids, base: base)]
        }
        var body: [UInt8] = [0x41]
        for pid in request.dropFirst() {
            guard let bytes = values[pid] else { return [] }
            body.append(pid)
            body += bytes
        }
        return [body]
    }

    private func transmission(_ command: [UInt8]) -> [[UInt8]] {
        switch command {
        case [0x03], [0x07], [0x0A]: return [[command[0] + 0x40, 0]]
        case [0x04]: return engineOff ? [[0x44]] : [[0x7F, 0x04, 0x22]]
        default:
            guard command.first == 0x01 else { return [] }
            return Self.mode01(command, values: [0x01: [0, 4, 0, 0], 0x0C: running ? [0x0B, 0xE0] : [0, 0], 0x0D: [0]])
        }
    }

    private func engine(_ command: [UInt8]) -> [[UInt8]] {
        switch command.first {
        case 0x01:
            // Exercise the alternate functional-address path on the V8 fixture.
            if vehicle == .escalade && header == 0x7E0 && command == [1, 0] { return [] }
            if command.dropFirst().contains(0x0C) { rpmSamples += 1 }
            return Self.mode01(command, values: sensors())
        case 0x06:
            guard command.count == 2 else { return [] }
            let mid = command[1]
            let counts: [UInt8] = vehicle == .escalade ? [0, 0, 0, 0, 0, 1, 0, 3] : [0, 0, 1, 0]
            if mid <= 0xA0, mid.isMultiple(of: 32) {
                let next: Set<UInt8> = mid == 0xA0 ? Set(counts.indices.map { 0xA2 + UInt8($0) }) : [mid + 32]
                return [[0x46, mid] + Self.bitmap(next, base: mid)]
            }
            let cylinder = Int(mid) - 0xA2
            guard counts.indices.contains(cylinder) else { return [] }
            var data: [UInt8] = [0x46]
            if vehicle == .escalade {
                data += [mid, 0x0B, 0x24, 0, UInt8(cylinder), 0, 0, 0xFF, 0xFF]
            }
            data += [mid, 0x0C, 0x24, 0, counts[cylinder], 0, 0, 0xFF, 0xFF]
            return [data]
        case 0x09 where vehicle == .escalade:
            // Deliberately artificial calibration names and verification numbers.
            switch command {
            case [9, 0]: return [[0x49, 0] + Self.bitmap([4, 6], base: 0)]
            case [9, 4]:
                var payload: [UInt8] = [0x49, 4, 2]
                for id in ["SIM-E92-ENGINE", "SIM-E92-SYSTEM"] {
                    payload += id.utf8
                    payload += Array(repeating: UInt8(0), count: 16 - id.utf8.count)
                }
                return [payload]
            case [9, 6]: return [[0x49, 6, 2, 0x00, 0x11, 0x22, 0x33, 0xAA, 0xBB, 0xCC, 0xDD]]
            default: return []
            }
        default:
            switch command {
            case [0x03]: return cleared ? [[0x43, 0]] : [[0x43, 1, 1, 0x72]]
            case [0x07]: return [[0x47, 0]]
            case [0x0A]: return [] // An optional service may return NO DATA.
            case [0x04]:
                guard header == 0x7DF else { return [] }
                guard engineOff else { return [[0x7F, 0x04, 0x22]] }
                cleared = true
                return [[0x7F, 0x04, 0x78], [0x44]]
            case [2, 2, 0]: return [[0x42, 2, 0, cleared ? 0 : 1, cleared ? 0 : 0x72]]
            case [2, 0, 0] where !cleared: return [[0x42, 0, 0, 0x08, 0x18, 0, 0]]
            case [2, 5, 0] where !cleared: return [[0x42, 5, 0, 0x80]]
            case [2, 0x0C, 0] where !cleared: return [[0x42, 0x0C, 0, 0x10, 0]]
            case [2, 0x0D, 0] where !cleared: return [[0x42, 0x0D, 0, 0]]
            default: return []
            }
        }
    }

    // Scenario state for the simulated cluster. It never becomes an OBD command.
    var simulatedCylinderMode: AFMMode? {
        guard vehicle == .escalade else { return nil }
        if !running { return .unknown }
        if coldStart && rpmSamples < 36 { return .v8 }
        let cycle = max(0, rpmSamples - 4) % 40
        return driving && (14...26).contains(cycle) ? .v4 : .v8
    }

    private func sensors() -> [UInt8: [UInt8]] {
        func word(_ n: Int) -> [UInt8] { [UInt8(n >> 8), UInt8(truncatingIfNeeded: n)] }
        // Both models start parked. A recording later moves through a synthetic
        // acceleration and deceleration; a diagnostic session remains stationary.
        let tick = running ? max(0, rpmSamples - 4) : 0
        let cycle = tick % 40
        let motion = coldStart ? min(15, max(0, tick - 3) * 3) : min(cycle, 40 - cycle, 12)
        let step = driving && running ? motion : 0
        var values: [UInt8: [UInt8]] = [
            0x01: cleared ? [0, 7, 0x65, 0x65] : [0x81, 7, 0x65, 0x04],
            0x03: [2, 0], 0x04: [UInt8(32 + step * 6)], 0x05: [135], 0x06: [128], 0x07: [112],
            0x0B: [UInt8(35 + step * 3)], 0x0C: word(running ? (760 + step * 100) * 4 : 0),
            0x0D: [UInt8(step * 4)], 0x0E: [144], 0x0F: [66], 0x10: word(running ? 300 + step * 250 : 0),
            0x11: [32], 0x13: [3], 0x15: [0x7F, 0xFF], 0x1C: [6], 0x1F: word(360),
            0x21: word(cleared ? 0 : 50), 0x2E: [16], 0x30: [cleared ? 0 : 3], 0x31: word(cleared ? 0 : 100),
            0x33: [100], 0x3C: word(5400), 0x41: [0, 7, 0x61, 0x21], 0x42: word(14300), 0x43: word(66),
            0x44: word(32768), 0x45: [24], 0x46: [52], 0x47: [32], 0x49: [32], 0x4A: [32], 0x4C: [32], 0x56: [128]
        ]
        if coldStart {
            // Each RPM response advances the *fixture* by 20 seconds. Exchange
            // timestamps still come from HostInstant on this Mac.
            let rise = 4 * min(tick, 18) + 2 * max(0, tick - 18)
            let coolant = tick < 32 ? -6 + rise : 93 + [0, 1, 0, -1][tick % 4]
            let idle = max(600, 1250 - tick * 45)
            values[0x04] = [running ? UInt8(40 + step * 4) : 0]
            values[0x05] = [UInt8(coolant + 40)]
            values[0x0C] = word(running ? (idle + step * 64) * 4 : 0)
            values[0x0F] = [UInt8(-7 + min(tick, 12) + 40)]
            values[0x10] = word(running ? idle + step * 130 : 0)
            values[0x1F] = word(min(tick * 20, 65535))
            values[0x42] = word(running ? 14400 : 12600)
            values[0x46] = [33] // −7 °C
        }
        if vehicle == .escalade {
            values[0x07] = [120]
            values[0x08] = [132]
            values[0x09] = [140]
            values[0x0A] = [165]
            values[0x13] = [0x33]
            values[0x14] = [138, 0xFF]
            values[0x18] = [92, 0xFF]
            values[0x19] = [114, 0xFF]
            values[0x2F] = [153]
            values[0x32] = [0xFF, 0xA3]
            values[0x3D] = word(5360)
            values[0x51] = [1]
            values[0x59] = word(500 + step * 40)
            values[0x5C] = [coldStart ? UInt8(34 + min(96, tick * 2)) : 130]
            values[0x5E] = word(running ? 42 + step * 15 : 0)
            // Exercise the optional torque page. These are synthetic inputs,
            // not a claim about the supported PIDs of a particular vehicle.
            values[0x61] = [UInt8(125 + step * 4)]
            values[0x62] = [UInt8(125 + step * 3)]
            values[0x63] = word(620)
        } else {
            values[0x23] = word(390 + step * 50)
            values[0x34] = [0x80, 0, 0x80, 0]
        }
        return values
    }

    private enum Issue: LocalizedError {
        case disconnected
        var errorDescription: String? { "Симулятор отключён." }
    }
}
