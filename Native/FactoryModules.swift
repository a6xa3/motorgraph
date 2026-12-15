import Foundation

/// Fault memory of the car's own modules, beyond the two or three that answer OBD-II: GMLAN service A9 on the
/// Escalade, UDS service 19 on the Q3, KWP service 18 over TP 2.0 for the Q3's older modules.
/// Reading only, no session, security or control request is ever sent.
@MainActor
struct FactoryModules {
    private struct Module { let request: Int, reply: Int, name: String }
    private struct Fault: Hashable { let code: String, type: String, status: UInt8, state: String }

    /// These answered service 19 on a real Q3 8U through the BROM S10. Its brakes (713) and body electronics (70E)
    /// stayed silent: that platform keeps them on TP 2.0.
    private static let audi = [
        Module(request: 0x7E1, reply: 0x7E9, name: "Коробка"),
        Module(request: 0x714, reply: 0x77E, name: "Приборная панель"),
        Module(request: 0x715, reply: 0x77F, name: "Подушки безопасности"),
        Module(request: 0x70C, reply: 0x776, name: "Рулевая колонка"),
        Module(request: 0x70A, reply: 0x774, name: "Парковочный ассистент"),
        Module(request: 0x754, reply: 0x7BE, name: "Корректор фар"),
    ]
    /// Modules behind TP 2.0 by channel. A real Q3 8U opened the gateway through the BROM S10. The brakes and the body come from
    /// a VCDS capture of a 2013 Jetta, the doors from a 2014 Audi A5. Coding bits: published lists for the Q3 8U.
    private static let older: [(channel: Int, name: String, coding: [(byte: Int, bit: Int, name: String)], length: Int)] = [
        (0x1F, "Шлюз", [], 0),
        (0x03, "ABS", [], 0),
        (0x20, "Бортовая электроника", [(0, 2, "Запирание дверей на ходу"), (0, 1, "Отпирание при извлечении ключа"),
                                        (14, 7, "Поворотный свет в противотуманках")], 30),
        (0x22, "Дверь водителя", [(4, 6, "Складывание зеркала с ключа")], 9),
        (0x23, "Дверь пассажира", [(4, 6, "Складывание зеркала с ключа")], 9),
    ]
    /// By the address a module reports about itself: the same CAN id belongs to different modules on different GM cars.
    private static let cadillac: [UInt8: String] = [
        0x11: "Двигатель", 0x18: "Коробка (TCM)", 0x1A: "Раздаточная коробка", 0x13: "Топливный насос", 0x28: "ABS (EBCM)",
        0x2B: "Стояночный тормоз", 0x2D: "Тормоза прицепа", 0x31: "Усилитель руля", 0x34: "Датчик угла руля", 0x38: "Подвеска",
        0x3A: "Уровень кузова", 0x40: "Кузов (BCM)", 0x45: "Шлюз", 0x58: "Подушки безопасности", 0x60: "Приборная панель",
        0x75: "Прицеп", 0x99: "Климат", 0xA4: "Дверь багажника", 0xA8: "Память сидений", 0xBB: "Парковочный ассистент",
    ]
    /// Asked even if the search did not find them, so that the report names a silent module.
    private static let expected: [Int: UInt8] = [0x7E0: 0x11, 0x7E2: 0x18, 0x241: 0x40, 0x243: 0x28]
    /// Recorded on a Silverado 2016 and an Escalade 2018 (OBDb, partly OVMS). Not confirmed on an Escalade 2016.
    private static let values: [(request: Int, reply: Int, did: Int, name: String, unit: String, size: Int, convert: (Int) -> Double)] = [
        (0x7E0, 0x7E8, 0x1940, "Масло коробки", "°C", 1, { Double($0 - 40) }),
        (0x7E0, 0x7E8, 0x1154, "Масло двигателя", "°C", 1, { Double($0 - 40) }),
        (0x241, 0x641, 0x5005, "Шина передняя левая", "бар", 2, { Double($0) / 1600 }),
        (0x241, 0x641, 0x5006, "Шина передняя правая", "бар", 2, { Double($0) / 1600 }),
        (0x241, 0x641, 0x5007, "Шина задняя правая", "бар", 2, { Double($0) / 1600 }),
        (0x241, 0x641, 0x5008, "Шина задняя левая", "бар", 2, { Double($0) / 1600 }),
    ]

    private let session: DiagnosticSession
    private let csv: DiagnosticCSV

    init(session: DiagnosticSession, folder: URL) throws {
        self.session = session
        csv = try DiagnosticCSV(folder.appendingPathComponent("module_faults.csv"),
                                columns: ["timestamp_utc", "request", "reply", "module", "code", "type", "status", "state", "note"])
    }

    func perform(_ vehicle: TripVehicle) async throws -> String {
        guard vehicle != .unspecified else { throw OBDIssue("Выберите автомобиль: адреса блоков у Audi и Cadillac разные.") }
        _ = try await session.parkedEngine()
        try await session.configure(["ATAT0", "ATSTFF"])
        // The next program on this adapter must not inherit the raw mode and filters.
        let report: [String]
        do {
            report = vehicle == .escalade ? try await readValues() + readCadillac() : try await readAudi() + readOlderAudi()
        } catch {
            if (try? await session.lines("ATWS")) != nil { throw error }
            throw OBDIssue((error is CancellationError ? "Операция остановлена." : error.localizedDescription)
                           + " Отсоедините сканер на 10 секунд: он мог остаться в особом режиме.")
        }
        // The report is complete, so a failure here only adds a line to it.
        do { _ = try await session.lines("ATWS") } catch let issue as OBDIssue {
            return (report + ["Сканер не вернулся в обычный режим: отсоедините его на 10 секунд. " + issue.localizedDescription]).joined(separator: "\n")
        }
        return report.joined(separator: "\n")
    }

    // MARK: Audi, UDS over ISO-TP

    private func readAudi() async throws -> [String] {
        var report = [String]()
        for module in Self.audi {
            let request = Self.id(module.request), reply = Self.id(module.reply)
            try await session.configure(["ATSH" + request, "ATCRA" + reply, "ATFCSH" + request, "ATFCSD30000A", "ATFCSM1"])
            let lines = try await session.lines("1902FF")
            var faults = [Fault](), note = ""
            if lines == ["NO DATA"] {
                note = "нет ответа"
            } else if let final = try? LiveOBD.finalResponse(lines, service: 0x19, address: reply) {
                if let data = try? LiveOBD.payload(final, address: reply) {
                    if data.starts(with: [0x59, 2]), data.count >= 3, (data.count - 3) % 4 == 0 {
                        faults = stride(from: 3, to: data.count, by: 4).compactMap { Self.uds(Array(data[$0..<($0 + 4)])) }
                    } else if data.count == 3, data[0] == 0x7F {
                        note = "отказ " + DiagnosticSession.hex(Int(data[2]))
                    } else { note = "ответ повреждён" }
                } else { note = "ответ повреждён" }
            } else { note = "ответ не получен" } // The receive filter keeps a late reply away from the next module.
            report += try publish(module, faults, note)
        }
        return report
    }

    private static func uds(_ record: [UInt8]) -> Fault? {
        let status = record[3]
        // Bits 4 and 6 alone mean "this test has not run yet".
        guard status & 0xAF != 0 else { return nil }
        let number = record[..<3].reduce(0) { $0 << 8 | Int($1) }
        // Older VAG modules put their own number here instead of an SAE code.
        let code = record[0] < 0x10 ? String(format: "%06X (VAG %d)", number, number) : DiagnosticSession.dtc(record[0], record[1])
        return Fault(code: code, type: record[0] < 0x10 ? "" : DiagnosticSession.hex(Int(record[2])), status: status,
                     state: status & 1 != 0 ? "активна" : status & 8 != 0 ? "сохранена" : status & 4 != 0 ? "ожидает подтверждения" : "была раньше")
    }

    // MARK: Audi, KWP over TP 2.0

    private func readOlderAudi() async throws -> [String] {
        do {
            // Protocol B is the same bus with variable frame length, which TP 2.0 needs.
            try await session.configure(["ATFCSM0", "ATPBC001", "ATTPB", "ATBI", "ATCAF0", "ATCFC0", "ATD0", "ATST12"])
        } catch let issue as OBDIssue {
            // After a timeout the next command fails too, so a lost link does not pass for a missing feature.
            return ["ABS и кузов не прочитаны: " + issue.localizedDescription.prefix(1).lowercased() + issue.localizedDescription.dropFirst()]
        }
        var report = [String]()
        for module in Self.older {
            let channel = DiagnosticSession.hex(module.channel)
            let answers = try await converse(module.channel, ["1802FF00"] + (module.coding.isEmpty ? [] : ["220600"]))
            var faults = [Fault](), note = answers == nil ? "нет ответа" : "ответ не получен"
            if let list = answers?["1802FF00"] {
                if list.first == 0x58, list.count >= 2, list.count == 2 + 3 * Int(list[1]) {
                    (faults, note) = (stride(from: 2, to: list.count, by: 3).map { Self.kwp(Array(list[$0..<($0 + 3)])) }, "")
                } else { note = list.count == 3 && list[0] == 0x7F ? "отказ " + DiagnosticSession.hex(Int(list[2])) : "ответ повреждён" }
            }
            report += try publish(module.name, ["TP", channel], faults, note)

            guard let coding = answers?["220600"] else { continue }
            let bytes = Array(coding.dropFirst(3)), text = bytes.map { DiagnosticSession.hex(Int($0)) }.joined()
            guard coding.starts(with: [0x62, 6, 0]) else {
                report.append("    Кодировка не прочитана: "
                              + (coding.count == 3 && coding[0] == 0x7F ? "отказ " + DiagnosticSession.hex(Int(coding[2])) : "ответ повреждён"))
                continue
            }
            try csv.write([session.sampleTime(), "TP", channel, module.name, "220600", "", "", "кодировка " + text, ""])
            report.append("    Кодировка: " + text)
            if bytes.count == module.length { // In a module with another length the same bits mean something else.
                report += module.coding.map { "    \($0.name) · " + (bytes[$0.byte] >> $0.bit & 1 == 1 ? "включено" : "выключено") }
            }
        }
        return report + ["Запросы к блокам с пометкой TP на Q3 не проверены. Значения кодировок взяты из опубликованных списков для Q3 8U."]
    }

    private static func kwp(_ record: [UInt8]) -> Fault {
        let state = ["была раньше", "сохранена", "ожидает подтверждения", "активна"][Int(record[2] >> 5 & 3)]
        return Fault(code: String(format: "%05d", Int(record[0]) << 8 | Int(record[1])), type: "", status: record[2], state: state)
    }

    /// Opens a channel, asks the questions in order and closes it. Without an answer to the opening the result is nil.
    private func converse(_ channel: Int, _ requests: [String]) async throws -> [String: [UInt8]]? {
        try await session.configure(["ATSH200", "ATCRA" + Self.id(0x200 + channel)])
        let opening = Self.frames(try await session.lines(DiagnosticSession.hex(channel) + "C00010000301")).frames.first?.data ?? []
        guard opening.count >= 6, opening[1] == 0xD0 else { return nil }
        let receive = Int(opening[3] & 7) << 8 | Int(opening[2]), send = Int(opening[5] & 7) << 8 | Int(opening[4])
        guard [3, 4, 7].contains(send >> 8) else { return nil }
        try await session.configure(["ATSH" + Self.id(send), "ATCRA" + Self.id(receive)])
        guard Self.frames(try await session.lines("A00F8AFF4AFF")).frames.first?.data.first == 0xA1 else { return nil }

        var answers = [String: [UInt8]](), expected: UInt8 = 0
        for (index, request) in requests.enumerated() {
            let pending = [0x7F, UInt8(request.prefix(2), radix: 16)!, 0x78]
            var command = String(format: "1%X%04X", index, request.count / 2) + request, body = [UInt8](), finished = false, waits = 0
            while !finished, waits < 20 {
                var fresh = false
                for (_, data) in Self.frames(try await session.lines(command)).frames where data[0] < 0x40 && data[0] & 15 == expected {
                    // A repeated packet has an old number, and after a lost one no number fits any more.
                    expected = (expected + 1) & 15
                    body += data.dropFirst()
                    fresh = true
                    finished = data[0] & 0x10 != 0
                }
                // A receipt. After it the module sends the rest of a long list or repeats what came too late.
                command = String(format: "B%X", expected)
                if finished, body.dropFirst(2).elementsEqual(pending) { (body, finished, fresh) = ([], false, false) }
                if !fresh { waits += 1 }
            }
            // No second question after silence: the late answer to the first would pass for the answer to it.
            guard finished, body.count > 2 else { break }
            _ = try await session.lines(command)
            let size = Int(body[0] & 0x7F) << 8 | Int(body[1])
            if body.count - 2 == size { answers[request] = Array(body.dropFirst(2)) }
        }
        _ = try await session.lines("A8")
        return answers
    }

    // MARK: Cadillac, GMLAN

    private func readValues() async throws -> [String] {
        var report = [String](), request = 0
        for value in Self.values {
            if request != value.request {
                request = value.request
                try await session.configure(["ATSH" + Self.id(value.request), "ATCRA" + Self.id(value.reply)])
            }
            let lines = try await session.lines(String(format: "22%04X", value.did)), time = session.sampleTime()
            let prefix = [0x62, UInt8(value.did >> 8), UInt8(value.did & 0xFF)]
            var reading = "", note = lines.joined(separator: " / ")
            if let data = try? DiagnosticSession.body(lines, address: Self.id(value.reply), prefix: prefix, size: value.size) {
                let raw = data.reduce(0) { $0 << 8 | Int($1) }
                if (1..<(1 << (8 * value.size) - 1)).contains(raw) { // All zeros and all ones mean "no value".
                    reading = String(format: value.unit == "°C" ? "%.0f" : "%.1f", value.convert(raw))
                    report.append("\(value.name) · \(reading) \(value.unit)")
                    note = ""
                }
            }
            try csv.write([time, Self.id(value.request), Self.id(value.reply), value.name, String(format: "22%04X", value.did), "",
                           "", reading.isEmpty ? "" : reading + " " + value.unit, note])
        }
        return report.isEmpty ? [] : report + ["Сверьте эти значения с приборной панелью.", ""]
    }

    /// Frames printed by the adapter in raw mode. Any other line means that some frames may be lost.
    private static func frames(_ lines: [String]) -> (frames: [(id: Int, data: [UInt8])], damaged: Bool) {
        var result = [(id: Int, data: [UInt8])](), damaged = false
        for line in lines where line != "NO DATA" {
            let fields = line.split(separator: " "), data = fields.dropFirst().compactMap { $0.count == 2 ? UInt8($0, radix: 16) : nil }
            if let first = fields.first, first.count == 3, let id = Int(first, radix: 16), !data.isEmpty, data.count == fields.count - 1 {
                result.append((id, data))
            } else { damaged = true }
        }
        return (result, damaged)
    }

    private static func gmReply(_ request: Int) -> Int { request >= 0x700 ? request + 8 : request + 0x400 }

    private func readCadillac() async throws -> [String] {
        var requests = Self.expected, report = [String]()
        // "Your diagnostic address?", one module at a time. A question to everybody would let ordinary traffic through the
        // filter, and the adapter would then wait for silence until the link times out.
        try await session.configure(["ATST64"])
        for request in [Int](0x240...0x25F) + [Int](0x7E0...0x7E7) {
            try await session.configure(["ATSH" + Self.id(request), "ATCRA" + Self.id(Self.gmReply(request))])
            guard let data = Self.frames(try await session.lines("1AB0")).frames.first?.data else { continue }
            if data.starts(with: [3, 0x5A, 0xB0]), data.count >= 4 { requests[request] = data[3] }
            else if data.starts(with: [3, 0x7F, 0x1A]), requests[request] == nil { requests[request] = 0 }
        }
        // The fault list arrives as single frames without ISO-TP, so the adapter must pass frames unchanged.
        try await session.configure(["ATCAF0", "ATCFC0", "ATSTFF"])
        for (request, address) in requests.sorted(by: { $0.key < $1.key }) {
            let reply = Self.gmReply(request), list = 0x500 | reply & 0xFF
            let module = Module(request: request, reply: reply, name: Self.cadillac[address] ?? "Блок " + (address == 0 ? Self.id(request) : DiagnosticSession.hex(Int(address))))
            // One filter for the list on 5xx and a refusal on the usual address, where no ordinary frame fits it.
            let pair = request >= 0x700 ? ["ATCF" + Self.id(list), "ATCM5FF"] : ["ATCF" + Self.id(list - 0x100), "ATCM4FF"]
            try await session.configure(["ATSH" + Self.id(request)] + (request >= 0x700 || Self.expected[request] != nil ? pair : ["ATCRA" + Self.id(list)]))
            var passes = [[Fault]](), refusal: UInt8?, complete = true
            for _ in 1...2 { // Nothing numbers these frames, so a lost one shows up only against a second pass.
                let answer = Self.frames(try await session.lines("03A9815A00000000"))
                var faults = [Fault](), ended = false
                for frame in answer.frames {
                    if frame.id == list, frame.data.count >= 5, frame.data[0] == 0x81 {
                        if frame.data[1...3].allSatisfy({ $0 == 0 }) { ended = true } else { faults.append(Self.gm(frame.data)) }
                    } else if frame.id == reply, frame.data.count >= 4, frame.data[1] == 0x7F, frame.data[2] == 0xA9, frame.data[3] != 0x78 {
                        refusal = frame.data[3]
                    }
                }
                complete = complete && ended && !answer.damaged
                passes.append(faults)
                if answer.frames.isEmpty && !answer.damaged { break }
            }
            var faults = [Fault]()
            for fault in passes.joined() where !faults.contains(fault) { faults.append(fault) }
            let whole = complete && passes.allSatisfy { Set($0) == Set(faults) }
            let note = whole ? "" : refusal.map { "отказ " + DiagnosticSession.hex(Int($0)) }
                ?? (faults.isEmpty && passes.count == 1 ? "нет ответа" : "список может быть неполным")
            report += try publish(module, faults, note)
        }
        return report + ["Запросы к блокам опубликованы для других машин GM, на Escalade 2016 не проверены."]
    }

    private static func gm(_ data: [UInt8]) -> Fault {
        let status = data[4]
        var states = [String]()
        if status & 0x02 != 0 { states.append("активна") } else if status & 0x40 != 0 { states.append("была после включения зажигания") }
        if status & 0x10 != 0 { states.append("в истории") }
        return Fault(code: DiagnosticSession.dtc(data[1], data[2]), type: DiagnosticSession.hex(Int(data[3])), status: status,
                     state: states.isEmpty ? "была после сброса" : states.joined(separator: ", "))
    }

    // MARK: Report

    private static func id(_ address: Int) -> String { String(format: "%03X", address) }

    private func publish(_ module: Module, _ faults: [Fault], _ note: String) throws -> [String] {
        try publish(module.name, [Self.id(module.request), Self.id(module.reply)], faults, note)
    }

    private func publish(_ name: String, _ address: [String], _ faults: [Fault], _ note: String) throws -> [String] {
        let time = session.sampleTime(), place = address.joined(separator: address[0] == "TP" ? " " : " → ")
        for fault in faults {
            try csv.write([time] + address + [name, fault.code, fault.type, DiagnosticSession.hex(Int(fault.status)), fault.state, note])
        }
        if faults.isEmpty { try csv.write([time] + address + [name, "", "", "", "", note.isEmpty ? "кодов нет" : note]) }
        let outcome = [faults.isEmpty ? (note.isEmpty ? "кодов нет" : nil) : "кодов: \(faults.count)", note.isEmpty ? nil : note]
        return ["\(name) · \(place) · " + outcome.compactMap { $0 }.joined(separator: " · ")]
            + faults.map { "    " + [$0.code, $0.type].filter { !$0.isEmpty }.joined(separator: " ") + " · " + $0.state }
    }
}
