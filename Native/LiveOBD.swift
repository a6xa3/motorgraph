import Foundation

struct LiveReading: Sendable {
    let pid: Int
    let name: String
    let unit: String
    let value: Double?
    let status: String
}

struct OBDIssue: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

enum OBDProfile: String, CaseIterable {
    case analysis, thermostat, basic, extended, pressure, fuel, load

    var title: String {
        switch self {
        case .analysis: return "Все параметры"
        case .thermostat: return "Термостат · холодный запуск"
        case .basic: return "Основные"
        case .extended: return "Расширенные"
        case .pressure: return "Давление"
        case .fuel: return "Топливная система"
        case .load: return "Нагрузка"
        }
    }

    static func preferredSensors(supported: Set<Int>?) -> (pressure: Int, oxygen: Int) {
        let pressure = supported?.contains(0x23) == false ? 0x59 : 0x23
        let oxygen = supported?.contains(0x34) == false ? 0x24 : 0x34
        return (pressure, oxygen)
    }

    func pids(supported: Set<Int>?) -> [Int]? {
        switch self {
        case .analysis: return nil
        case .thermostat: return [0x0C, 0x05, 0x0F, 0x46, 0x0D, 0x04, 0x1F, 0x42, 0x10]
        case .basic: return [0x0C, 0x05, 0x0D, 0x0F, 0x42]
        case .extended:
            let sensors = Self.preferredSensors(supported: supported)
            return [0x0C, 0x11, 0x49, 0x4C, 0x43, 0x33, 0x3C, 0x3D, sensors.pressure, sensors.oxygen, 0x44]
        case .pressure: return [0x0C, 0x23, 0x59, 0x0A, 0x06, 0x07, 0x08, 0x09, 0x0B]
        case .fuel: return [0x0C, 0x05, 0x06, 0x07, 0x08, 0x09, 0x24, 0x34, 0x10, 0x5E, 0x03, 0x44,
                            0x0A, 0x14, 0x18, 0x15, 0x19, 0x2F, 0x32]
        case .load: return [0x0C, 0x04, 0x0B, 0x0F, 0x0E, 0x10, 0x61, 0x62, 0x63]
        }
    }
}

struct OBDChannel {
    let pid: Int, name: String, unit: String, size: Int, valueBytes: Int
    let mask: Int
    let signed: Bool
    let scale: Double, offset: Double

    init(_ pid: Int, _ name: String, _ unit: String, _ size: Int,
         scale: Double = 1, offset: Double = 0, valueBytes: Int? = nil, mask: Int = .max,
         signed: Bool = false) {
        self.pid = pid
        self.name = name
        self.unit = unit
        self.size = size
        self.valueBytes = valueBytes ?? size
        self.mask = mask
        self.signed = signed
        self.scale = scale
        self.offset = offset
    }

    func reading(_ value: Double?, _ status: String) -> LiveReading {
        LiveReading(pid: pid, name: name, unit: unit, value: value, status: status)
    }

    func value(_ bytes: ArraySlice<UInt8>) throws -> Double {
        guard bytes.count == size else { throw OBDIssue("Неверная длина данных \(name)") }
        let raw = bytes.prefix(valueBytes).reduce(0) { ($0 << 8) | Int($1) }
        let modulus = 1 << (valueBytes * 8)
        let value = signed && raw >= modulus / 2 ? raw - modulus : (raw & mask)
        return Double(value) * scale + offset
    }
}

/// A framed CAN ERROR is an adapter report, not a missing ELM prompt.
/// Shift the next transaction away from a periodic collision. Bursts may
/// alternate with successful replies, so retain their level for a short run.
struct CANPacing {
    private var level = 0
    private var clean = 0
    var recentFault: Bool { level > 0 }

    mutating func delay(afterCANError failed: Bool) -> TimeInterval {
        guard failed else {
            if level > 0 {
                clean += 1
                if clean >= 12 { level = 0 }
            }
            return 0
        }
        clean = 0
        let pauses = [0.043, 0.079, 0.127, 0.223]
        level = min(level + 1, pauses.count)
        return pauses[level - 1]
    }
}

private struct OBDPollQueue {
    struct Item {
        let channels: [OBDChannel]
        let once: Bool
        var proven = false
    }
    private(set) var items: [Item] = []

    mutating func add(_ channels: [OBDChannel], grouped: Bool, once: Bool = false) {
        // Service 41 uses one byte. Keep each auxiliary reply within the other
        // six payload bytes of an ISO-TP single frame, avoiding a flow-control trip.
        var current: [OBDChannel] = []
        var used = 0
        for channel in channels {
            let cost = 1 + channel.size
            if !current.isEmpty && (!grouped || used + cost > 6) {
                items.append(Item(channels: current, once: once))
                current = []
                used = 0
            }
            current.append(channel)
            used += cost
        }
        if !current.isEmpty { items.append(Item(channels: current, once: once)) }
    }

    mutating func retireFirst(status: String) {
        var item = items.removeFirst()
        if status != "ok" && item.channels.count > 1 && !(item.proven && status == "CAN ERROR") {
            // Only this combination failed. Recover one PID per future slot
            // so slow sensors cannot block the fast measurements in a burst.
            items.insert(contentsOf: item.channels.map { Item(channels: [$0], once: item.once) }, at: 0)
        } else if !item.once {
            item.proven = status == "ok"
            items.append(item)
        }
    }
}

private enum FastGroup: Equatable {
    case initial, proven, resumed
    case singles, recovering(Int), stoppedAt(ContinuousClock.Instant)

    var enabled: Bool { self == .initial || self == .proven || self == .resumed }
}

private struct PartialPIDReply: LocalizedError {
    let hasValue: Bool
    var errorDescription: String? { "ЭБУ вернул часть запрошенных PID" }
}

@MainActor
enum LiveOBD {
    // SAE J1979 Mode 01. Marker PIDs are only read when the preceding page advertises them.
    static let maskPages = [0, 0x20, 0x40, 0x60]
    static let channels = [
        OBDChannel(0x0C, "rpm", "rpm", 2, scale: 0.25),
        OBDChannel(0x34, "equiv_ratio_current_b1s1", "ratio", 4, scale: 1 / 32768, valueBytes: 2),
        OBDChannel(0x24, "equiv_ratio_b1s1", "ratio", 4, scale: 1 / 32768, valueBytes: 2),
        OBDChannel(0x10, "maf", "g/s", 2, scale: 0.01),
        OBDChannel(0x44, "commanded_equiv_ratio", "ratio", 2, scale: 1 / 32768),
        OBDChannel(0x23, "rail_pressure", "kPa", 2, scale: 10),
        OBDChannel(0x59, "rail_pressure_absolute", "kPa_abs", 2, scale: 10),
        OBDChannel(0x5C, "oil_temperature", "C", 1, offset: -40),
        OBDChannel(0x5E, "engine_fuel_rate", "L/h", 2, scale: 0.05),
        OBDChannel(0x06, "stft_b1", "%", 1, scale: 100 / 128, offset: -100),
        OBDChannel(0x07, "ltft_b1", "%", 1, scale: 100 / 128, offset: -100),
        OBDChannel(0x08, "stft_b2", "%", 1, scale: 100 / 128, offset: -100),
        OBDChannel(0x09, "ltft_b2", "%", 1, scale: 100 / 128, offset: -100),
        OBDChannel(0x0A, "fuel_pressure", "kPa", 1, scale: 3),
        OBDChannel(0x0D, "speed", "km/h", 1),
        OBDChannel(0x11, "throttle", "%", 1, scale: 100 / 255),
        OBDChannel(0x05, "coolant", "C", 1, offset: -40),
        OBDChannel(0x0B, "map", "kPa_abs", 1),
        OBDChannel(0x0E, "timing", "deg", 1, scale: 0.5, offset: -64),
        OBDChannel(0x04, "load", "%", 1, scale: 100 / 255),
        OBDChannel(0x01, "mil_on", "on/off", 4, scale: 1 / 128, valueBytes: 1, mask: 0x80),
        OBDChannel(0x03, "fuel_status", "bitmask", 2),
        OBDChannel(0x0F, "iat", "C", 1, offset: -40),
        OBDChannel(0x13, "oxygen_sensor_locations", "bitmask", 1),
        OBDChannel(0x14, "o2_b1s1_voltage", "V", 2, scale: 1 / 200, valueBytes: 1),
        OBDChannel(0x15, "o2_b1s2_voltage", "V", 2, scale: 1 / 200, valueBytes: 1),
        OBDChannel(0x18, "o2_b2s1_voltage", "V", 2, scale: 1 / 200, valueBytes: 1),
        OBDChannel(0x19, "o2_b2s2_voltage", "V", 2, scale: 1 / 200, valueBytes: 1),
        OBDChannel(0x1C, "obd_standard", "code", 1),
        OBDChannel(0x1F, "engine_run_time", "s", 2),
        OBDChannel(0x21, "distance_with_mil", "km", 2),
        OBDChannel(0x2E, "evap_purge_command", "%", 1, scale: 100 / 255),
        OBDChannel(0x2F, "fuel_level", "%", 1, scale: 100 / 255),
        OBDChannel(0x30, "warmups_since_clear", "count", 1),
        OBDChannel(0x31, "distance_since_clear", "km", 2),
        OBDChannel(0x32, "evap_vapor_pressure", "Pa", 2, scale: 0.25, signed: true),
        OBDChannel(0x33, "barometric_pressure", "kPa_abs", 1),
        OBDChannel(0x3C, "catalyst_temp_b1s1", "C", 2, scale: 0.1, offset: -40),
        OBDChannel(0x3D, "catalyst_temp_b2s1", "C", 2, scale: 0.1, offset: -40),
        OBDChannel(0x41, "readiness_this_drive", "bitmask", 4),
        OBDChannel(0x42, "ecu_voltage", "V", 2, scale: 0.001),
        OBDChannel(0x43, "absolute_load", "%", 2, scale: 100 / 255),
        OBDChannel(0x45, "relative_throttle", "%", 1, scale: 100 / 255),
        OBDChannel(0x46, "ambient_temperature", "C", 1, offset: -40),
        OBDChannel(0x47, "throttle_b", "%", 1, scale: 100 / 255),
        OBDChannel(0x49, "accelerator_d", "%", 1, scale: 100 / 255),
        OBDChannel(0x4A, "accelerator_e", "%", 1, scale: 100 / 255),
        OBDChannel(0x4C, "commanded_throttle", "%", 1, scale: 100 / 255),
        OBDChannel(0x51, "fuel_type", "code", 1),
        OBDChannel(0x56, "secondary_o2_trim_b1", "%", 1, scale: 100 / 128, offset: -100),
        OBDChannel(0x61, "driver_demand_torque", "%", 1, offset: -125),
        OBDChannel(0x62, "actual_engine_torque", "%", 1, offset: -125),
        OBDChannel(0x63, "reference_engine_torque", "Nm", 2),
    ]

    static func payload(_ lines: [String], address: String = "7E8") throws -> [UInt8] {
        if lines == ["CAN ERROR"] { throw OBDIssue("CAN ERROR") }
        if lines == ["NO DATA"] { throw OBDIssue("NO DATA · нет данных от \(address)") }
        let frames: [[UInt8]] = try lines.map { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let source = fields.first, source == address, (3...9).contains(fields.count) else {
                throw OBDIssue("Нет однозначного CAN-ответа \(address)")
            }
            return try fields.dropFirst().map { field in
                guard field.utf8.count == 2, field.allSatisfy(\.isHexDigit),
                      let byte = UInt8(field, radix: 16) else { throw OBDIssue("Некорректный байт CAN") }
                return byte
            }
        }
        guard let first = frames.first else { throw OBDIssue("Пустой ответ CAN") }
        let pci = Int(first[0])
        if pci < 0x10 {
            guard frames.count == 1, (1...7).contains(pci), first.count >= 1 + pci else {
                throw OBDIssue("Неверная длина или повтор одиночного кадра ISO-TP")
            }
            return Array(first[1...pci])
        }
        guard pci >> 4 == 1, first.count == 8 else { throw OBDIssue("Нет начального кадра ISO-TP") }
        let size = ((pci & 15) << 8) + Int(first[1])
        guard size > 7 else { throw OBDIssue("Неверная длина ISO-TP") }
        var bytes = Array(first.dropFirst(2))
        for (index, frame) in frames.dropFirst().enumerated() {
            let needed = min(7, size - bytes.count)
            guard needed > 0, frame.count > needed,
                  Int(frame[0]) == (0x20 | ((index + 1) % 16)) else {
                throw OBDIssue("Повреждена последовательность ISO-TP")
            }
            bytes.append(contentsOf: frame.dropFirst().prefix(needed))
        }
        guard bytes.count == size else { throw OBDIssue("Неполный ответ ISO-TP") }
        return bytes
    }

    /// An ELM prompt can precede the ECU's final response. Sending another
    /// request after a lone NRC 78 could attribute that late response to it.
    static func finalResponse(_ lines: [String], service: UInt8, address: String = "7E8") throws -> [String] {
        let pending: [UInt8] = [0x7F, service, 0x78]
        func isPending(_ line: String) -> Bool {
            line.contains("7F") && line.contains("78") && (try? payload([line], address: address)) == pending
        }
        guard lines.contains(where: isPending) else { return lines }
        let final = Array(lines.drop(while: isPending))
        guard let data = try? payload(final, address: address),
              data.first == (service | 0x40) ||
              (data.count == 3 && data.starts(with: [0x7F, service]) && data != pending) else {
            throw OBDIssue("ЭБУ \(address) отложил ответ. Опрос остановлен без однозначного результата.")
        }
        return final
    }

    private static func decode(_ lines: [String], _ requested: [OBDChannel]) throws -> [LiveReading] {
        let data = try payload(lines)
        guard data.first == 0x41 else { throw OBDIssue("ЭБУ не подтвердил Mode 01") }
        var values: [Int: Double] = [:]
        var index = 1
        while index < data.count {
            let pid = Int(data[index])
            index += 1
            guard let channel = requested.first(where: { $0.pid == pid }), values[pid] == nil,
                  data.count - index >= channel.size else { throw OBDIssue("Неверный или повторный PID") }
            values[pid] = try channel.value(data[index..<(index + channel.size)])
            index += channel.size
        }
        guard values.count == requested.count else { throw PartialPIDReply(hasValue: !values.isEmpty) }
        return requested.map { $0.reading(values[$0.pid], "ok") }
    }

    static func responseLines(_ raw: String) throws -> [String] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.last == ">", !text.dropLast().contains(">") else {
            throw OBDIssue("Нарушена граница ответа ELM. Опрос остановлен.")
        }
        return text.dropLast().split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        }.filter { !$0.isEmpty }
    }

    static func setup(ask: (String) async throws -> String) async throws {
        for command in ["ATI", "ATWS", "ATE0", "ATL0", "ATS1", "ATH1", "ATSP6", "ATCAF1", "ATSH7E0"] {
            try Task.checkCancellation()
            var reply = try responseLines(await ask(command))
            try Task.checkCancellation()
            if reply.first == command { reply.removeFirst() }
            if command == "ATI" || command == "ATWS" {
                guard reply.count == 1, reply[0].range(of: #"^ELM327[ \t]+V?[0-9]+(?:\.[0-9]+)+[A-Z]?$"#,
                                                       options: .regularExpression) != nil else {
                    throw OBDIssue("Не удалось подтвердить ELM327 через \(command)")
                }
            } else if reply != ["OK"] {
                throw OBDIssue("Адаптер не подтвердил \(command)")
            }
        }
    }

    static func validateTiming(duration: Double?, interval: Double) throws {
        guard interval.isFinite && interval >= 0, duration.map({ $0.isFinite && $0 > 0 }) ?? true else {
            throw OBDIssue("Интервал должен быть неотрицательным, а длительность записи — положительной.")
        }
    }

    static func run(profile: OBDProfile = .analysis, duration: Double? = nil, interval: Double = 0,
                    requireStationaryAtStart: Bool = false, onEngineAddress: (String) throws -> Void = { _ in },
                    onSupported: (Set<Int>) throws -> Void = { _ in },
                    beforePolling: (String) async throws -> Void = { _ in },
                    onReady: () -> Void = {},
                    ask: (String) async throws -> String,
                    onPacket: ([LiveReading]) throws -> Void) async throws {
        try validateTiming(duration: duration, interval: interval)
        func lines(for command: String, service: UInt8? = nil) async throws -> [String] {
            try Task.checkCancellation()
            let reply = try await ask(command)
            try Task.checkCancellation()
            let lines = try responseLines(reply)
            guard let service else { return lines }
            return try finalResponse(lines, service: service)
        }
        try await setup(ask: ask)

        var available = Set<Int>()
        var pacing = CANPacing()
        var requestID = "7E0"
        for base in maskPages {
            if base == 0x60 && profile != .analysis && profile != .load { break }
            let query = String(format: "01%02X", base)
            var reply = try await lines(for: query, service: 0x01)
            if base == 0 && reply == ["NO DATA"] {
                // Some engines answer the functional request only. Restrict its
                // responses to the ECM before using any measurements or line-count hints.
                for setting in ["ATSH7DF", "ATCRA7E8"] {
                    guard try await lines(for: setting) == ["OK"] else {
                        throw OBDIssue("Сканер не подтвердил \(setting) для чтения двигателя.")
                    }
                }
                reply = try await lines(for: query, service: 0x01)
                guard reply != ["NO DATA"] else {
                    throw OBDIssue("Двигатель не ответил на стандартный запрос OBD-II через 7E0 и 7DF. Ответы сохранены в RAW.")
                }
                requestID = "7DF"
            }
            // Some adapters return a complete NO DATA for the optional torque page.
            // Keep the earlier masks. A transport error still ends the session.
            if base == 0x60 && reply == ["NO DATA"] { break }
            if base == 0x60 && reply == ["CAN ERROR"] {
                try await Task.sleep(for: .seconds(pacing.delay(afterCANError: true)))
                break
            }
            let data = try payload(reply)
            guard data.count == 6, data[0] == 0x41, data[1] == UInt8(base) else {
                throw OBDIssue("Повреждена маска поддерживаемых PID")
            }
            if base == 0 { try onEngineAddress(requestID) }
            let mask = data.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            for bit in 0..<32 where mask & (UInt32(1) << (31 - bit)) != 0 {
                available.insert(base + bit + 1)
            }
            if !available.contains(base + 32) { break }
        }
        try onSupported(available)
        func supported(_ ids: [Int]) -> [OBDChannel] {
            ids.compactMap { id in available.contains(id) ? channels.first { $0.pid == id } : nil }
        }
        let sensors = OBDProfile.preferredSensors(supported: available)
        let fast = supported([0x0C, sensors.oxygen, 0x10, 0x44, sensors.pressure, 0x5E])
        let priority = supported([0x06, 0x08, 0x0D, 0x07, 0x09, 0x11, 0x05, 0x0B, 0x0E, 0x04])
        let fixed = supported([0x13, 0x1C, 0x51, 0x63])
        // Keep the proven fast request unchanged. Sample matching banks and
        // requested/actual torque in the same response whenever both exist.
        let pairs = [[0x14, 0x18], [0x15, 0x19], [0x3C, 0x3D], [0x61, 0x62]]
            .map(supported).filter { $0.count == 2 }
        let assigned = Set((fast + priority + fixed + pairs.flatMap { $0 }).map(\.pid))
        // Equal-size background fields pack together: two 16-bit values or
        // three 8-bit values fit one frame. Retain numeric PID order within a size.
        let background = channels.filter { available.contains($0.pid) && !assigned.contains($0.pid) }
            .sorted { $0.size == $1.size ? $0.pid < $1.pid : $0.size > $1.size }
        let needsStop = requireStationaryAtStart || profile == .thermostat
        if needsStop && !available.contains(0x0D) {
            throw OBDIssue("ЭБУ не объявил PID скорости. Проверить стоянку не удалось.")
        }
        guard !assigned.isEmpty || !background.isEmpty else {
            throw OBDIssue("Нет поддерживаемых каналов опроса")
        }
        var consecutiveErrors = 0
        // Start timing after discovery and the initial stationarity check. An in-flight
        // exchange always finishes before the duration limit takes effect.
        var started: TimeInterval?
        var nextAllowed: TimeInterval?
        func canSend() async throws -> Bool {
            try Task.checkCancellation()
            guard let started else { return true }
            if let nextAllowed {
                let wake = duration.map { min(nextAllowed, started + $0) } ?? nextAllowed
                while true {
                    let remaining = wake - ProcessInfo.processInfo.systemUptime
                    if remaining <= 0 { break }
                    try await Task.sleep(for: .seconds(min(remaining, 60)))
                }
            }
            return duration.map { ProcessInfo.processInfo.systemUptime - started < $0 } ?? true
        }
        func didSend(canError: Bool) throws {
            if consecutiveErrors >= 3 { throw OBDIssue("Три некорректных ответа подряд. Опрос остановлен.") }
            let delay = interval + pacing.delay(afterCANError: canError)
            nextAllowed = delay > 0 ? ProcessInfo.processInfo.systemUptime + delay : nil
        }

        var group = FastGroup.singles
        func read(_ requested: [OBDChannel], fastGroup: Bool = false) async throws -> [LiveReading] {
            guard try await canSend() else { return [] }
            let command = "01" + requested.map { String(format: "%02X", $0.pid) }.joined()
            let reply: [String]
            do {
                reply = try await lines(for: command, service: 0x01)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try onPacket(requested.map { $0.reading(nil, error.localizedDescription) })
                throw error
            }
            let canError = reply == ["CAN ERROR"]
            let results: [LiveReading]
            do {
                results = try decode(reply, requested)
                consecutiveErrors = 0
                if fastGroup, group == .initial { group = .proven }
                if group == .recovering(3), results.contains(where: { $0.pid == 0x0D && $0.value == 0 }) {
                    group = .stoppedAt(.now)
                }
            } catch {
                results = requested.map { $0.reading(nil, error.localizedDescription) }
                consecutiveErrors += 1
                // Skip an isolated CAN fault without breaking a proven group.
                // On a burst, require healthy singles and fresh zero speed.
                let keepGroup = canError && (group == .proven || group == .resumed) && !pacing.recentFault
                if fastGroup && !keepGroup {
                    // The prompt, CAN address, ISO-TP and all returned PID
                    // values must be complete before considering a partial 41.
                    let transient = canError || reply == ["NO DATA"] || (error as? PartialPIDReply)?.hasValue == true
                    group = group == .proven && transient ? .recovering(0) : .singles
                } else if case .recovering = group {
                    group = canError ? .recovering(0) : .singles
                }
            }
            try onPacket(results)
            try didSend(canError: canError)
            return results
        }

        var stoppedAtStart = false
        if (profile == .analysis || needsStop), let speed = priority.first(where: { $0.pid == 0x0D }) {
            let reading = try await read([speed])
            stoppedAtStart = reading.first?.value == 0
            if needsStop && !stoppedAtStart {
                throw OBDIssue("Для начала проверки нужна стоянка и подтверждённая скорость 0 км/ч.")
            }
        }
        // The adapter is still in spaced mode. Only after this hook can the
        // fast reader send ATS0 and learn reply lengths for telemetry.
        try Task.checkCancellation()
        try await beforePolling(requestID)
        if profile == .thermostat && !available.isSuperset(of: [0x0C, 0x05]) {
            throw OBDIssue("Для проверки термостата нужны обороты (0C) и температура охлаждающей жидкости (05). ЭБУ не подтвердил оба параметра.")
        }
        let selected = profile.pids(supported: available).map(supported)
        if selected?.isEmpty == true { throw OBDIssue("ЭБУ не объявил ни одного PID выбранного профиля.") }
        try Task.checkCancellation()
        onReady()
        started = ProcessInfo.processInfo.systemUptime
        nextAllowed = nil
        if let selected {
            while true {
                for channel in selected {
                    if try await read([channel]).isEmpty { return }
                }
                await Task.yield()
            }
        }
        if stoppedAtStart && fast.count > 1 { group = .initial }
        var priorityQueue = OBDPollQueue(), backgroundQueue = OBDPollQueue()
        priorityQueue.add(priority, grouped: stoppedAtStart)
        backgroundQueue.add(fixed, grouped: stoppedAtStart, once: true)
        for pair in pairs { backgroundQueue.add(pair, grouped: stoppedAtStart) }
        backgroundQueue.add(background, grouped: stoppedAtStart)
        enum Slot { case priority, background, fastOnly }
        // One optional auxiliary transaction per fast round. With no group
        // support, favour the original driving signals and still rotate the rest.
        let slots: [Slot] = stoppedAtStart
            ? [.priority, .background, .priority, .fastOnly, .priority, .background]
            : [.priority, .priority, .priority, .priority, .background]
        var slot = 0
        var backgroundTurn = 0
        var misfires = LiveMisfires()
        while true {
            try Task.checkCancellation()
            if case .stoppedAt(let time) = group {
                // Only the very next request after a routine speed reading can
                // resume grouping. Check freshness after the configured delay.
                guard try await canSend() else { return }
                group = time.duration(to: .now) <= .seconds(1) ? .resumed : .singles
            }
            if group.enabled {
                if try await read(fast, fastGroup: true).isEmpty { return }
            }
            if !group.enabled {
                var complete = true
                for channel in fast {
                    let packet = try await read([channel])
                    if packet.isEmpty { return }
                    if packet.first?.status != "ok" { complete = false }
                }
                if complete, case .recovering(let rounds) = group { group = .recovering(min(3, rounds + 1)) }
            }
            let turn = slots[slot]
            slot = (slot + 1) % slots.count
            if turn == .background { backgroundTurn = (backgroundTurn + 1) % 6 }
            if turn != .fastOnly || fast.isEmpty {
                if turn == .background, backgroundTurn == 0, let command = misfires.nextCommand {
                    guard try await canSend() else { return }
                    let reply: [String]
                    do {
                        reply = try await lines(for: command, service: 0x06)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        let failed = misfires.consume(nil, failure: error.localizedDescription)
                        if !failed.isEmpty { try onPacket(failed) }
                        throw error
                    }
                    let canError = reply == ["CAN ERROR"]
                    let packet = misfires.consume(try? payload(reply), failure: canError ? "CAN ERROR" : "invalid_mode06")
                    if !packet.isEmpty { try onPacket(packet) }
                    if canError || packet.contains(where: { $0.status != "ok" }) {
                        consecutiveErrors += 1
                        if case .recovering = group { group = .recovering(0) }
                    } else if !packet.isEmpty {
                        consecutiveErrors = 0
                    }
                    try didSend(canError: canError)
                } else if let item = priorityQueue.items.first, turn == .priority || backgroundQueue.items.isEmpty {
                    let packet = try await read(item.channels)
                    if packet.isEmpty { return }
                    priorityQueue.retireFirst(status: packet[0].status)
                } else if let item = backgroundQueue.items.first {
                    let packet = try await read(item.channels)
                    if packet.isEmpty { return }
                    backgroundQueue.retireFirst(status: packet[0].status)
                } else if fast.isEmpty {
                    throw OBDIssue("Прочитаны все доступные статические параметры. Каналов для записи нет.")
                }
            }
            await Task.yield()
        }
    }
}
