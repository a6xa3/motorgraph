import Foundation

/// Current engine identification as returned by Service 09. CALIDs and CVNs
/// are independent lists. They do not prove a programming history or a match.
struct EngineCalibration: Codable, Sendable, Equatable {
    var requestAddress: String
    var calids: [String] = []
    var cvns: [String] = []
    var errors: [String: String] = [:]
    var mask: UInt32?

    func summary(simulation: Bool) -> String {
        let title = simulation ? "ЭБУ двигателя · симуляция" : "ЭБУ двигателя"
        guard mask != nil else { return title + " · CALID / CVN недоступны · нет ответа с картой параметров Mode 09" }
        func display(_ values: [String], _ command: String) -> String {
            errors[command] ?? (values.isEmpty ? "нет данных" : values.joined(separator: ", "))
        }
        return [
            title + " · " + requestAddress + " → 7E8",
            "CALID · " + display(calids, "0904"),
            "CVN · " + display(cvns, "0906")
        ].joined(separator: "\n")
    }
}

enum OBDDiagnosticAction {
    case checkEngine
    case modules(vehicle: TripVehicle)
    case faults(vehicle: TripVehicle)
    case clear(vehicle: TripVehicle)
}

@MainActor
enum OBDDiagnostics {
    static func run(_ action: OBDDiagnosticAction, in folder: URL, simulation: Bool = false,
                    sampleTime: @escaping @MainActor () -> String = { HostInstant.now().utc },
                    onCalibration: ((EngineCalibration) throws -> Void)? = nil,
                    ask: @escaping @MainActor (String) async throws -> String) async throws -> String {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let session = DiagnosticSession(ask: ask, sampleTime: sampleTime)
        try await LiveOBD.setup(ask: ask)
        switch action {
        case .checkEngine:
            let address = try await session.selectEngine()
            var identification: EngineCalibration?
            if let onCalibration {
                try await session.readCalibration(requestAddress: address) { info in
                    identification = info
                    try onCalibration(info)
                }
            }
            let report = try await session.checkEngine(in: folder).summary
            guard let identification else { return report }
            return report + "\n" + identification.summary(simulation: simulation)
        case let .modules(vehicle):
            return try await session.scanModules(in: folder, vehicle: vehicle, simulation: simulation,
                                                 onCalibration: onCalibration)
        case let .faults(vehicle):
            return try await FactoryModules(session: session, folder: folder).perform(vehicle)
        case let .clear(vehicle):
            return try await ClearCodes(session: session, folder: folder, vehicle: vehicle).perform()
        }
    }
}

final class DiagnosticCSV {
    private let file: FileHandle

    init(_ url: URL, columns: [String]) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        file = try FileHandle(forWritingTo: url)
        try write(columns)
    }

    deinit { try? file.close() }

    func write(_ fields: [String]) throws {
        let line = fields.map { field in
            field.rangeOfCharacter(from: CharacterSet(charactersIn: ",\"\r\n")) != nil
                ? "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : field
        }.joined(separator: ",") + "\r\n"
        try file.write(contentsOf: Data(line.utf8))
    }
}

@MainActor
struct DiagnosticSession {
    let ask: @MainActor (String) async throws -> String
    let sampleTime: @MainActor () -> String
    static let services = [(3, "stored"), (7, "pending"), (10, "permanent")]
    static let broadcast = ["ATSH7DF", "ATCF7E8", "ATCM7F8"]

    func lines(_ command: String) async throws -> [String] {
        try Task.checkCancellation()
        let raw = try await ask(command)
        try Task.checkCancellation()
        return try LiveOBD.responseLines(raw)
    }

    // Resolve pending responses before the recoverable, per-field decoding step.
    // A missing final frame must stop polling on this connection.
    private func response(to command: String, address: String = "7E8") async throws -> [String] {
        guard let service = UInt8(command.prefix(2), radix: 16) else { throw OBDIssue("Некорректный сервис OBD-II") }
        return try LiveOBD.finalResponse(await lines(command), service: service, address: address)
    }

    func configure(_ commands: [String]) async throws {
        for command in commands {
            guard try await lines(command) == ["OK"] else { throw OBDIssue("Адаптер не подтвердил \(command).") }
        }
    }

    static func body(_ lines: [String], address: String = "7E8", prefix: [UInt8],
                     size: Int? = nil) throws -> ArraySlice<UInt8> {
        let payload = try LiveOBD.payload(lines, address: address)
        guard payload.starts(with: prefix) else { throw OBDIssue("Неверный сервис или параметр в ответе \(address)") }
        let bytes = payload.dropFirst(prefix.count)
        guard size == nil || size == bytes.count else { throw OBDIssue("Неверная длина ответа \(address)") }
        return bytes
    }

    static func groups(_ lines: [String]) throws -> [String: [String]] {
        var addresses = [String: [String]]()
        for line in lines {
            let fields = line.split(separator: " ")
            guard let first = fields.first, first.count == 3, let address = Int(first, radix: 16),
                  (0x7E8...0x7EF).contains(address), (3...9).contains(fields.count),
                  fields.dropFirst().allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }) else {
                throw OBDIssue("Некорректный ответ OBD-II: \(line)")
            }
            addresses[String(first), default: []].append(line)
        }
        guard !addresses.isEmpty else { throw OBDIssue("Пустой ответ OBD-II") }
        return addresses
    }

    func selectEngine() async throws -> String {
        var address = "7E0"
        var response = try await self.response(to: "0100")
        if response == ["NO DATA"] {
            address = "7DF"
            try await configure(["ATSH7DF", "ATCRA7E8"])
            response = try await self.response(to: "0100")
        }
        _ = try Self.body(response, prefix: [0x41, 0x00], size: 4)
        return address
    }

    /// The engine's request address, once it has confirmed that the car stands still.
    func parkedEngine() async throws -> String {
        let address = try await selectEngine()
        let speed = try Self.body(await response(to: "010D"), prefix: [0x41, 0x0D], size: 1)
        guard speed.first == 0 else { throw OBDIssue("Для опроса блоков остановите автомобиль.") }
        return address
    }

    static func hex(_ byte: Int) -> String { String(format: "%02X", byte) }

    /// Self-checks of a petrol engine that have not finished since the last clear (SAE J1979, PID 01).
    static func unfinishedMonitors(_ bytes: ArraySlice<UInt8>) -> [String]? {
        let data = Array(bytes)
        guard data.count == 4, data[1] & 8 == 0 else { return nil }
        let continuous = ["пропуски зажигания", "топливная система", "компоненты"]
        let periodic = ["катализатор", "подогрев катализатора", "EVAP", "вторичный воздух", "кондиционер",
                        "датчики O₂", "подогрев O₂", "EGR/VVT"]
        return continuous.indices.filter { data[1] >> $0 & 1 == 1 && data[1] >> ($0 + 4) & 1 == 1 }.map { continuous[$0] }
            + periodic.indices.filter { data[2] >> $0 & 1 == 1 && data[3] >> $0 & 1 == 1 }.map { periodic[$0] }
    }

    static func dtc(_ a: UInt8, _ b: UInt8) -> String {
        ["P", "C", "B", "U"][Int(a >> 6)] + String(format: "%X%X%02X", (a >> 4) & 3, a & 15, b)
    }

    static func codes(_ bytes: ArraySlice<UInt8>) throws -> [String] {
        guard let count = bytes.first, bytes.count == 1 + 2 * Int(count) else {
            throw OBDIssue("Неверное число кодов DTC")
        }
        let pairs = Array(bytes.dropFirst())
        return stride(from: 0, to: pairs.count, by: 2).map { dtc(pairs[$0], pairs[$0 + 1]) }
    }

    static func bitmap(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    static func channels(in mask: UInt32, base: Int) -> [OBDChannel] {
        LiveOBD.channels.filter {
            $0.pid > base && $0.pid < base + 32 && mask & (UInt32(1) << (32 - ($0.pid - base))) != 0
        }.sorted { $0.pid < $1.pid }
    }

    static func save(_ object: [String: Any], at url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    /// `lost` lists requests whose reply never arrived whole. A refusal is an answer, and so is NO DATA,
    /// except inside a freeze frame: there the ECU has already announced the value.
    /// shortcut: an ECU that never returns an announced value blocks clearing, relax this if a real car does.
    func checkEngine(in folder: URL) async throws -> (summary: String, lost: [String]) {
        var report = [String: Any](), errors = [String: String](), frame = [String: Any]()
        var lost = [String](), unfinished: [String]?
        func save() throws {
            report["errors"] = errors
            report["freeze_frame_0"] = frame
            try Self.save(report, at: folder.appendingPathComponent("check_engine.json"))
        }
        func read<T>(_ command: String, _ prefix: [UInt8], _ size: Int? = nil,
                     convert: (ArraySlice<UInt8>) throws -> T) async throws -> T? {
            let response = try await self.response(to: command)
            do { return try convert(Self.body(response, prefix: prefix, size: size)) }
            catch {
                errors[command] = "\(error.localizedDescription) · \(response.joined(separator: " / "))"
                let announced = command.hasPrefix("02") && command != "020200"
                if response != ["NO DATA"] || announced, (try? LiveOBD.payload(response)) == nil { lost.append(command) }
                return nil
            }
        }
        do {
            if let bytes = try await read("0101", [0x41, 1], 4, convert: { $0 }), let state = bytes.first {
                unfinished = Self.unfinishedMonitors(bytes)
                report["unfinished_monitors"] = unfinished
                report["mil"] = state & 0x80 != 0
                report["stored_count"] = Int(state & 0x7F)
            }
            for (service, name) in Self.services {
                report[name] = try await read(Self.hex(service), [UInt8(0x40 + service)], convert: Self.codes)
            }
            if let trigger = try await read("020200", [0x42, 2, 0], 2, convert: Array.init),
               trigger.contains(where: { $0 != 0 }) {
                frame["dtc"] = Self.dtc(trigger[0], trigger[1])
                for base in LiveOBD.maskPages {
                    guard let mask = try await read("02\(Self.hex(base))00", [0x42, UInt8(base), 0], 4,
                                                    convert: Self.bitmap) else { break }
                    for channel in Self.channels(in: mask, base: base) {
                        if let value = try await read("02\(Self.hex(channel.pid))00", [0x42, UInt8(channel.pid), 0],
                                                      channel.size, convert: channel.value) {
                            frame[channel.name] = ["value": value, "unit": channel.unit]
                        }
                    }
                    if mask & 1 == 0 { break }
                }
            }
        } catch {
            report["interrupted"] = error is CancellationError ? "Операция остановлена." : error.localizedDescription
            try save()
            throw error
        }
        try save()
        let mil = (report["mil"] as? Bool).map { $0 ? "вкл." : "выкл." } ?? "неизвестно"
        func display(_ key: String) -> String {
            guard let codes = report[key] as? [String] else { return "нет данных" }
            return codes.isEmpty ? "0" : codes.joined(separator: ", ")
        }
        var summary = [
            "MIL \(mil) · Сохранённые коды: \(display("stored"))",
            "Ожидающие: \(display("pending")) · Постоянные: \(display("permanent"))",
        ]
        if let unfinished {
            summary.append("Самопроверки: " + (unfinished.isEmpty ? "все завершены" : "не завершены — " + unfinished.joined(separator: ", ")))
        }
        if let code = frame["dtc"] as? String { summary.append("Код, вызвавший стоп-кадр: \(code)") }
        if !errors.isEmpty {
            summary.append("Ошибок чтения: \(errors.count) (\(errors.keys.sorted().joined(separator: ", ")))")
        }
        return (summary.joined(separator: "\n"), lost)
    }

    // SAE J1979 Service 09 on ISO 15765-4: one count, followed by fixed-size records.
    static func calibrationRecords(_ bytes: ArraySlice<UInt8>, infoType: UInt8) throws -> [String] {
        let width = infoType == 4 ? 16 : 4
        guard [4, 6].contains(infoType), let count = bytes.first, count > 0,
              bytes.count == 1 + Int(count) * width else { throw OBDIssue("Неверная длина данных калибровки") }
        let start = bytes.startIndex + 1
        return try stride(from: start, to: bytes.endIndex, by: width).map { offset in
            let record = bytes[offset..<(offset + width)]
            if infoType == 6 { return record.map { Self.hex(Int($0)) }.joined() }
            let text = record.prefix(while: { $0 != 0 })
            guard text.contains(where: { $0 != 0x20 }), text.allSatisfy({ (0x20...0x7E).contains($0) }),
                  record.dropFirst(text.count).allSatisfy({ $0 == 0 }) else {
                throw OBDIssue("Недопустимый текст CALID")
            }
            return String(decoding: text, as: UTF8.self)
        }
    }

    /// Called once on an already configured, spaced ELM session, before ATS0.
    /// On a terminal error never send recovery commands; the caller closes the link.
    func readCalibration(requestAddress: String, onUpdate: (EngineCalibration) throws -> Void) async throws {
        let result = try await collectCalibration(requestAddress: requestAddress) { _, snapshot in
            try onUpdate(snapshot)
        }
        if result.requestAddress != requestAddress {
            // Live discovery starts 7E0 with ATWS defaults, or 7DF already filtered to 7E8.
            // The BROM S10 answers "?" to ATCRA without an address.
            try await configure(["ATSH7E0", "ATCRA7E8"])
        }
    }

    /// The inventory and live recorder consume the very same responses. Emit a
    /// snapshot after each attempted field so a later timeout cannot lose CALIDs.
    private func collectCalibration(requestAddress: String,
                                    onSample: (String, EngineCalibration) throws -> Void) async throws -> EngineCalibration {
        guard requestAddress == "7E0" || requestAddress == "7DF" else {
            throw OBDIssue("Неизвестный адрес запроса двигателя.")
        }
        var result = EngineCalibration(requestAddress: requestAddress)

        func response09(_ command: String, pid: UInt8) async throws -> [String] {
            var reply = try await lines(command)
            if let echo = reply.first, echo == command || echo == "09 " + command.suffix(2) {
                reply.removeFirst()
            }
            let final = try LiveOBD.finalResponse(reply, service: 0x09)
            if final.count < reply.count {
                // A positive reply for a different field cannot resolve NRC 78.
                let payload = try LiveOBD.payload(final)
                if payload.first == 0x49, !payload.starts(with: [0x49, pid]) {
                    throw OBDIssue("Не получен итоговый ответ двигателя на \(command). Опрос остановлен.")
                }
            }
            return final
        }

        func read(_ pid: UInt8) async throws {
            let command = "09" + Self.hex(Int(pid))
            var reply: [String]
            do {
                reply = try await response09(command, pid: pid)
                if pid == 0, requestAddress == "7E0", reply == ["NO DATA"] {
                    try await configure(["ATSH7DF", "ATCRA7E8"])
                    result.requestAddress = "7DF"
                    reply = try await response09(command, pid: pid)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result.errors[command] = error.localizedDescription
                try onSample(command, result)
                throw error
            }
            do {
                let body = try Self.body(reply, prefix: [0x49, pid], size: pid == 0 ? 4 : nil)
                if pid == 0 {
                    let mask = Self.bitmap(body)
                    result.mask = mask
                    for info in [4, 6] where mask & (UInt32(1) << (32 - info)) == 0 {
                        result.errors["09" + Self.hex(info)] = "ЭБУ не объявил"
                    }
                } else {
                    let values = try Self.calibrationRecords(body, infoType: pid)
                    if pid == 4 { result.calids = values } else { result.cvns = values }
                }
            } catch {
                // A complete, delimited reply may legitimately lack this field.
                result.errors[command] = error.localizedDescription
            }
            try onSample(command, result)
        }

        try await read(0)
        if result.mask != nil {
            if result.errors["0904"] == nil { try await read(4) }
            if result.errors["0906"] == nil { try await read(6) }
        }
        return result
    }

    func engineCalibration(csv: DiagnosticCSV, simulation: Bool,
                           onCalibration: ((EngineCalibration) throws -> Void)? = nil) async throws -> String {
        let status = simulation ? "simulation" : "ok"
        try await configure(["ATSH7E0", "ATCRA7E8"])
        let info = try await collectCalibration(requestAddress: "7E0") { command, snapshot in
            let time = sampleTime()
            try onCalibration?(snapshot)
            let name: String
            let values: [String]
            switch command {
            case "0900":
                name = "vehicle_info_bitmap"
                values = snapshot.mask.map { [String(format: "%08X", $0)] } ?? []
            case "0904":
                name = "calibration_id"
                values = snapshot.calids
            default:
                name = "cvn"
                values = snapshot.cvns
            }
            if let error = snapshot.errors[command] {
                try csv.write([time, "7E8", command, name, "", "", error])
            }
            for (index, value) in values.enumerated() {
                let field = command == "0900" ? name : "\(name)_\(index + 1)"
                try csv.write([time, "7E8", command, field, value, "", status])
            }
        }
        return info.summary(simulation: simulation)
    }

    func scanModules(in folder: URL, vehicle: TripVehicle, simulation: Bool,
                     onCalibration: ((EngineCalibration) throws -> Void)? = nil) async throws -> String {
        let engine = try await parkedEngine()
        try await configure(Self.broadcast)
        let groups = try Self.groups(await lines("0100"))
        let addresses = try groups.keys.sorted().filter { ecu in
            let final = try LiveOBD.finalResponse(groups[ecu] ?? [], service: 1, address: ecu)
            return (try? Self.body(final, address: ecu, prefix: [0x41, 0], size: 4)) != nil
        }
        guard !addresses.isEmpty else { throw OBDIssue("Нет валидных ответов на общий запрос OBD-II.") }
        let csv = try DiagnosticCSV(folder.appendingPathComponent("modules.csv"),
                                    columns: ["timestamp_utc", "ecu", "command", "parameter", "value", "unit", "status"])
        var summary = ["Ответили OBD-блоки · " + addresses.joined(separator: ", ")]
        if (vehicle == .escalade || onCalibration != nil) && addresses.contains("7E8") {
            summary.append(try await engineCalibration(csv: csv, simulation: simulation, onCalibration: onCalibration))
        }
        for ecu in addresses {
            guard let address = Int(ecu, radix: 16) else { throw OBDIssue("Некорректный адрес OBD-II") }
            let request = ecu == "7E8" ? engine : String(format: "%03X", address - 8)
            try await configure(["ATSH\(request)", "ATCRA\(ecu)"])
            func read<T>(_ command: String, _ name: String, _ prefix: [UInt8], _ size: Int? = nil,
                         unit: String = "", convert: (ArraySlice<UInt8>) throws -> T) async throws -> T? {
                let response: [String]
                do { response = try await self.response(to: command, address: ecu) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    try csv.write([sampleTime(), ecu, command, name, "", unit, error.localizedDescription])
                    throw error
                }
                let time = sampleTime()
                let result: T
                do { result = try convert(Self.body(response, address: ecu, prefix: prefix, size: size)) }
                catch {
                    try csv.write([time, ecu, command, name, "", unit, error.localizedDescription])
                    return nil
                }
                try csv.write([time, ecu, command, name, String(describing: result), unit, "ok"])
                return result
            }
            for base in stride(from: 0, through: 0xE0, by: 32) {
                guard let mask = try await read("01\(Self.hex(base))", "pid_bitmap", [0x41, UInt8(base)], 4,
                                                convert: Self.bitmap) else { break }
                for channel in Self.channels(in: mask, base: base) {
                    _ = try await read("01\(Self.hex(channel.pid))", channel.name, [0x41, UInt8(channel.pid)],
                                       channel.size, unit: channel.unit, convert: channel.value)
                }
                if mask & 1 == 0 { break }
            }
            for (service, name) in Self.services {
                _ = try await read(Self.hex(service), name, [UInt8(0x40 + service)]) {
                    let codes = try Self.codes($0)
                    return codes.isEmpty ? "0 DTC" : codes.joined(separator: ", ")
                }
            }
        }
        return summary.joined(separator: "\n")
    }
}

