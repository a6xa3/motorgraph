import Foundation

@MainActor
@main
private enum FactoryModuleChecks {
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw OBDIssue("FailedCheck: " + message) }
    }

    static var sent = [String]()

    /// Setup and standstill replies shared by every scripted car. `modules` answers the rest by header.
    /// From the `failing` command on, the link is dead.
    static func scan(_ vehicle: TripVehicle, speed: UInt8 = 0, refusing refused: String? = nil, failing: String? = nil,
                     modules: @escaping (_ header: String, _ command: String) -> String)
        async throws -> (summary: String, csv: String, sent: [String]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("motorgraph-units-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var header = "", dead = false, gate = CommandGate()
        sent = []
        let summary = try await OBDDiagnostics.run(.faults(vehicle: vehicle), in: folder, sampleTime: { "WIRE_TIME" }) { command in
            try gate.check(command)
            dead = dead || command == failing
            if dead { throw OBDIssue("Сканер не ответил") }
            sent.append(command)
            if command == refused { return "?\r>" }
            if command == "ATI" || command == "ATWS" { return "ELM327 v1.5\r>" }
            if command.hasPrefix("ATSH") { header = String(command.dropFirst(4)) }
            if command.hasPrefix("AT") { return "OK\r>" }
            if command == "0100" { return "7E8 06 41 00 BE 1F A8 13\r>" }
            if command == "010D" { return String(format: "7E8 03 41 0D %02X\r>", speed) }
            return modules(header, command) + "\r>"
        }
        return (summary, try String(contentsOf: folder.appendingPathComponent("module_faults.csv"), encoding: .utf8), sent)
    }

    /// Invented codes in the frame layout that GMLAN service A9 uses.
    static func cadillac() async throws {
        var bodyReads = 0
        let result = try await scan(.escalade) { header, command in
            switch (header, command) {
            case ("7E0", "221940"): return "7E8 04 62 19 40 81"
            case ("7E0", "221154"): return "7E8 03 7F 22 31"
            case ("241", "225005"): return "641 05 62 50 05 0E 9C"
            case ("241", "225006"): return "641 05 62 50 05 0E 9C" // Someone else's tyre is not this one.
            case ("241", "225007"): return "641 05 62 50 07 FF FF"
            case ("241", "225008"): return "641 05 62 50 08 00 00"
            case ("241", "1AB0"): return "641 03 5A B0 40"
            case ("243", "1AB0"): return "643 03 5A B0 28"
            case ("24C", "1AB0"): return "64C 03 5A B0 E7" // A module this app has no name for.
            case ("242", "1AB0"): return "642 03 7F 1A 11" // It is there, it only does not introduce itself.
            case ("241", "03A9815A00000000"):
                bodyReads += 1
                // The first pass loses a frame and still ends properly.
                return (bodyReads == 1 ? "" : "541 81 90 01 04 10 00 00 00\r")
                    + "641 03 7F A9 78 00 00 00 00\r541 81 C1 40 00 12 00 00 00\r541 81 00 00 00 00 00 00 00"
            case ("243", "03A9815A00000000"): return "543 81 00 00 00 00 00 00 00"
            case ("7E2", "03A9815A00000000"): return "7EA 03 7F A9 11 00 00 00 00"
            case ("24C", "03A9815A00000000"): return "54C 81 40 35 5A 02 00 00 00\rBUFFER FULL"
            case ("242", "03A9815A00000000"): return "542 81 00 00 00 00 00 00 00"
            default: return "NO DATA"
            }
        }
        let text = result.summary
        try check(text.contains("Масло коробки · 89 °C") && text.contains("Шина передняя левая · 2.3 бар"), "Values: \(text)")
        try check(!text.contains("Масло двигателя ·") && !text.contains("Шина передняя правая ·") && !text.contains("Шина задняя"), "A refusal became a value: \(text)")
        try check(text.contains("Кузов (BCM) · 241 → 641 · кодов: 2") && text.contains("U0140 00 · активна")
                  && text.contains("B1001 04 · в истории"), "Body module: \(text)")
        try check(text.contains("список может быть неполным") && text.contains("ABS (EBCM) · 243 → 643 · кодов нет")
                  && text.contains("Коробка (TCM) · 7E2 → 7EA · отказ 11"), "ABS and gearbox: \(text)")
        try check(text.contains("Двигатель · 7E0 → 7E8 · нет ответа"), "A silent module must be named: \(text)")
        try check(text.contains("Блок E7 · 24C → 64C") && text.contains("Блок 242 · 242 → 642 · кодов нет"), "Unknown modules: \(text)")
        try check(text.contains("Запросы к блокам опубликованы для других машин GM, на Escalade 2016 не проверены"), "Unverified requests: \(text)")
        try check(result.csv.contains("24C,64C") && result.csv.contains("C0035,5A,02"), "CSV: \(result.csv)")
        try check(bodyReads == 2 && result.sent.last == "ATWS", "Two passes and a clean adapter at the end")
        let raw = result.sent.firstIndex(of: "ATCAF0")!
        try check(result.sent[raw...].allSatisfy { !$0.hasPrefix("01") && !$0.hasPrefix("22") }, "Ordinary request in raw mode")
        try check(Set(result.sent[raw...].filter { !$0.hasPrefix("AT") }) == ["03A9815A00000000"]
                  && !result.sent.contains("ATSH101") && result.sent[..<(raw + 2)].last == "ATCFC0", "Raw part: \(result.sent[raw...])")
        // Ordinary traffic behind these filters would keep the adapter waiting until the link times out.
        try check(result.sent.contains("ATCRA542") && result.sent.contains("ATCRA54C") && !result.sent.contains("ATCF442"), "Filters: \(result.sent)")
    }

    /// Splits a payload into TP 2.0 packets the way the captured modules do.
    static func packets(_ payload: String, from first: Int) -> String {
        let bytes = stride(from: 0, to: payload.count, by: 2).map { String(payload.dropFirst($0).prefix(2)) }
        let body = ["00", String(format: "%02X", bytes.count)] + bytes
        return stride(from: 0, to: body.count, by: 7).enumerated().map { index, start in
            let last = start + 7 >= body.count
            return "300 " + String(format: "%X%X ", last ? 1 : 2, (first + index) % 16) + body[start...].prefix(7).joined(separator: " ")
        }.joined(separator: "\r")
    }

    /// The channel of a real Q3 gateway and the exchange order of a VCDS capture from a related Jetta.
    /// The codings of the body and of the driver's door come from a scan published at
    /// https://forums.ross-tech.com/index.php?threads/21326/, the rest is invented.
    static func olderAudi(_ header: String, _ command: String) -> String {
        switch (header, command) {
        case ("200", "1FC00010000301"): return "21F 00 D0 00 03 2E 03 01"
        case ("200", "20C00010000301"): return "220 00 D0 00 03 38 03 01"
        case ("200", "22C00010000301"): return "222 00 D0 00 03 C2 04 01"
        case ("200", "03C00010000301"): return "203 00 D0 00 03 3A 03 01"
        case ("33A", "A00F8AFF4AFF"): return "300 A1 0F 8A FF 4A FF"
        // "Wait" (78) comes first, the list itself only after the receipt.
        case ("33A", "1000041802FF00"): return "300 B1\r" + packets("7F1878", from: 0)
        case ("33A", "B1"): return packets("5801051864", from: 1)
        case ("32E", "A00F8AFF4AFF"), ("338", "A00F8AFF4AFF"), ("4C2", "A00F8AFF4AFF"): return "300 A1 0F 8A FF 4A FF"
        // The second packet waits for a receipt in the middle of the list.
        case ("32E", "1000041802FF00"): return "300 B1\r300 20 00 08 58 02 05 18 64\r300 01 08 1E"
        case ("32E", "B2"): return "300 12 24"
        case ("338", "1000041802FF00"): return "300 B1\r" + packets("5800", from: 0)
        case ("338", "110003220600"):
            // The receipt was late, so the module repeats its last packet.
            return "300 10 00 02 58 00\r300 B2\r" + packets("62060006000A2CE803F3C0241849C0218401CCD7F327AAA16F812BE4088F8400C5", from: 1)
        case ("4C2", "1000041802FF00"): return "300 B1\r" + packets("7F1811", from: 0)
        case ("4C2", "110003220600"): return "300 B2\r" + packets("620600011E06205C20000000", from: 1)
        case ("200", "23C00010000301"): return "223 00 D0 00 03 C3 04 01"
        case ("4C3", "A00F8AFF4AFF"): return "300 A1 0F 8A FF 4A FF"
        // This list is late: the adapter has stopped listening before it comes.
        case ("4C3", "1000041802FF00"): return "300 B1"
        case ("4C3", "B0"): return packets("5800", from: 0)
        case ("4C3", "110003220600"): return "300 B2\r" + packets("7F227F", from: 1)
        case (_, "A8"): return "300 A8"
        default: return "NO DATA"
        }
    }

    /// Replies have the shape recorded on a real Q3. The codes are invented.
    static func audi() async throws {
        let result = try await scan(.audiQ3) { header, command in
            guard command == "1902FF" else { return olderAudi(header, command) }
            switch header {
            case "7E1": return "7E9 07 59 02 FF 00 12 34 28"
            case "714": return "77E 10 0B 59 02 99 C1 00 00\r77E 21 10 90 01 00 10 AA AA"
            case "715": return "77F 03 7F 19 78"
            case "70C": return "776 03 7F 19 78\r776 10 0B 59 02 19 01 23 04\r776 21 08 90 72 12 01 AA AA"
            case "70A": return "774 10 0B 59 02 19 C1 40 00"
            default: return "NO DATA"
            }
        }
        let text = result.summary
        try check(text.contains("Коробка · 7E1 → 7E9 · кодов: 1") && text.contains("001234 (VAG 4660) · сохранена"), "Gearbox: \(text)")
        try check(text.contains("Приборная панель · 714 → 77E · кодов нет"), "An unfinished test is not a fault: \(text)")
        try check(text.contains("Подушки безопасности · 715 → 77F · ответ не получен"), "Late answer: \(text)")
        try check(text.contains("012304 (VAG 74500) · сохранена") && text.contains("B1072 12 · активна"), "Steering: \(text)")
        try check(text.contains("Парковочный ассистент · 70A → 774 · ответ повреждён"), "Cut reply: \(text)")
        try check(text.contains("Корректор фар · 754 → 7BE · нет ответа"), "Silent module: \(text)")
        try check(text.contains("Шлюз · TP 1F · кодов: 2") && text.contains("01304 · активна") && text.contains("02078 · сохранена"), "Gateway: \(text)")
        try check(text.contains("ABS · TP 03 · кодов: 1\n    01304 · активна"), "Brakes asked for patience: \(text)")
        try check(text.contains("Запросы к блокам с пометкой TP на Q3 не проверены"), "Unverified requests: \(text)")
        try check(text.contains("Бортовая электроника · TP 20 · кодов нет") && text.contains("Запирание дверей на ходу · включено")
                  && text.contains("Отпирание при извлечении ключа · включено") && text.contains("Поворотный свет в противотуманках · выключено"),
                  "Body coding: \(text)")
        try check(text.contains("Дверь водителя · TP 22 · отказ 11") && text.contains("Складывание зеркала с ключа · включено")
                  && text.contains("Дверь пассажира · TP 23 · кодов нет\n    Кодировка не прочитана: отказ 7F"), "Doors: \(text)")
        try check(result.csv.contains("06000A2CE803F3C0241849C0218401CCD7F327AAA16F812BE4088F8400C5"), "The coding itself is the proof: \(result.csv)")
        let raw = result.sent.firstIndex(of: "ATCAF0")!
        try check(Set(result.sent[..<raw].filter { !$0.hasPrefix("AT") }) == ["0100", "010D", "1902FF"], "Audi requests: \(result.sent)")
        try check(result.sent[raw...].filter { !$0.hasPrefix("AT") }.allSatisfy {
            $0.wholeMatch(of: #/[0-9A-F]{2}C00010000301|A00F8AFF4AFF|1[0-9A-F]000(3220600|41802FF00)|B[0-9A-F]|A8/#) != nil
        } && result.sent.last == "ATWS", "Audi packets: \(result.sent[raw...])")

        // A module that confirms the question and never answers. Its channel gets no second question:
        // a late list must not pass for a coding.
        let mute = try await scan(.audiQ3) { header, command in
            switch (header, command) {
            case ("200", "20C00010000301"), ("338", "A00F8AFF4AFF"): return olderAudi(header, command)
            case ("338", "1000041802FF00"): return "300 B1"
            default: return "NO DATA"
            }
        }
        try check(mute.summary.contains("Шлюз · TP 1F · нет ответа") && mute.summary.contains("Бортовая электроника · TP 20 · ответ не получен")
                  && !mute.sent.contains("110003220600") && mute.sent.contains("A8") && mute.sent.count < 120, "Mute module: \(mute.summary) \(mute.sent)")

        // An adapter without the variable frame length still gives the first half of the report.
        let plain = try await scan(.audiQ3, refusing: "ATPBC001") { _, command in command == "1902FF" ? "NO DATA" : "?" }
        try check(plain.summary.contains("Коробка · 7E1 → 7E9 · нет ответа") && plain.summary.contains("адаптер не подтвердил ATPBC001"), plain.summary)
    }

    static func refusals() async throws {
        for vehicle in [TripVehicle.audiQ3, .escalade] {
            do {
                _ = try await scan(vehicle, speed: 5) { _, command in fatalError("Asked a moving car: " + command) }
                throw OBDIssue("FailedCheck: moving car")
            } catch { try check(error.localizedDescription.contains("остановите"), error.localizedDescription) }
        }
        do {
            _ = try await scan(.unspecified) { _, command in fatalError("Asked an unknown car: " + command) }
            throw OBDIssue("FailedCheck: unknown car")
        } catch { try check(error.localizedDescription.contains("Выберите автомобиль"), error.localizedDescription) }
        do {
            _ = try await scan(.escalade, refusing: "ATCFC0") { _, _ in "NO DATA" }
            throw OBDIssue("FailedCheck: adapter without raw mode")
        } catch {
            try check(error.localizedDescription.contains("ATCFC0") && !error.localizedDescription.contains("Отсоедините")
                      && sent.last == "ATWS", "Raw mode left on: \(error.localizedDescription)")
        }
        // After a timeout or a stop nothing can be sent any more, so the owner has to reset the adapter.
        do {
            _ = try await scan(.escalade, failing: "03A9815A00000000") { _, _ in "NO DATA" }
            throw OBDIssue("FailedCheck: dead link")
        } catch {
            try check(error.localizedDescription.contains("Сканер не ответил") && error.localizedDescription.contains("Отсоедините сканер на 10 секунд"),
                      error.localizedDescription)
        }
        let stopped = Task {
            try await scan(.escalade) { _, command in
                if command == "03A9815A00000000" { withUnsafeCurrentTask { $0?.cancel() } }
                return "NO DATA"
            }
        }
        do {
            _ = try await stopped.value
            throw OBDIssue("FailedCheck: stop ignored")
        } catch {
            try check(error.localizedDescription.contains("Операция остановлена. Отсоедините сканер"), error.localizedDescription)
        }
    }

    /// With ATCAF0 "0104" is no longer "engine load" but a frame that clears codes.
    static func rawGate() throws {
        func passes(_ command: String, after setup: [String], clear: Bool = false) -> Bool {
            var gate = CommandGate()
            if clear { gate.allowClearOnce() }
            for step in setup { try? gate.check(step) }
            return (try? gate.check(command)) != nil
        }
        for command in ["0104", "04", "0100", "03", "023E00", "02013E", "0210030000000000", "ATCAF1", "FE013E0000000000",
                        "FE01040000000000", "03A9825A00000000", "10000104", "1000021089", "1000032E0600", "14FF00", "100003220601", "A3", "FE021AB000000000", "1AB0", "ATSH101", "1902FF", "221940"] {
            try check(!passes(command, after: ["ATCAF0"], clear: true), "Raw mode would send " + command)
            try check(!passes(command, after: ["ATCAF0", "ATWS"], clear: true), "Raw mode ended too early for " + command)
            try check(!passes(command, after: ["ATPBC001", "ATTPB", "ATBI"], clear: true), "Protocol B would send " + command)
        }
        // After the reset the adapter adds a length byte again, and these frames would become other services.
        for command in ["1000041802FF00", "1100041802FF00", "110003220600", "03A9815A00000000", "ATSH7E0", "ATCAF0"] {
            try check(!passes(command, after: ["ATCAF0", "ATWS"]), "Frame sent in ordinary mode: " + command)
        }
        for setup in [["ATPBC001"], ["ATPBC001", "ATTPB"], ["ATPBC001", "ATTPB", "ATBI"], ["ATCAF0", "ATWS"]] {
            let next = ["ATTPB", "ATBI", "ATCAF0", "ATWS"][setup.contains("ATWS") ? 3 : setup.count - 1]
            try check(passes(next, after: setup), "\(next) refused after \(setup)")
        }
        for command in ["1FC00010000301", "A00F8AFF4AFF", "1F0003220600", "1100041802FF00", "B0", "A8", "ATSH200", "ATSH32E", "ATSH790", "ATSH4C2",
                        "ATCRA300", "ATCFC0", "ATST12", "03A9815A00000000", "ATSH243", "ATSH7E2", "ATCF541", "ATCM4FF", "ATWS"] {
            try check(passes(command, after: ["ATCAF0"]), "Raw mode refuses " + command)
        }
        for command in ["FE021AB000000000", "ATSH101", "03A9815A00000000", "1A90", "1AB4", "1AB000", "0700", "1903FF", "14FFFFFF", "221941", "225009", "22194000", "ATCRA"] {
            try check(!passes(command, after: []), "Ordinary mode would send " + command)
        }
        // Permission to clear belongs to the engine, not to whichever module was asked last.
        for setup in [["ATSH241"], ["ATSH715"], ["ATSH7DF", "ATSH7E1"]] {
            try check(!passes("04", after: setup, clear: true), "Clear would go to \(setup)")
        }
        for setup in [[], ["ATSH7DF"], ["ATSH7E0"], ["ATSH241", "ATWS"]] {
            try check(passes("04", after: setup, clear: true), "Clear refused after \(setup)")
        }
        for command in ["1AB0", "ATSH243", "ATCRA64E", "1902FF", "221940", "221154", "225008", "ATSH70C", "ATFCSH70C", "ATFCSD30000A", "ATFCSM1", "ATCRA776"] {
            try check(passes(command, after: []), "Ordinary mode refuses " + command)
        }
    }

    static func texts() async throws {
        let texts = DTCText(URL(fileURLWithPath: "Native/dtc.tsv"))
        let report = "Сохранённые: P0172, P1101, P0172 · CVN C0035AAB · CALID 1X0000A"
        let audi = texts.explain(report, vehicle: .audiQ3), gm = texts.explain(report, vehicle: .escalade)
        try check(audi.hasPrefix(report) && audi.components(separatedBy: "\nP0172 — Богатая смесь").count == 2, "Generic: \(audi)")
        try check(audi.contains("\nP1101 — ") && !texts.explain(report, vehicle: .unspecified).contains("P1101 —"),
                  "A maker's code needs the maker")
        try check(!gm.contains("C0035 —") && !gm.contains("U0115 —"), "Part of a longer number: \(gm)")
        try check(texts.explain("Кодов нет", vehicle: .audiQ3) == "Кодов нет", "Nothing to explain")
        try check(DTCText(nil).explain(report, vehicle: .audiQ3) == report, "A missing file must not hide the report")
        // A wrong cylinder sends the owner to the wrong place: check every numbered family against its scheme.
        for cylinder in 1...12 {
            for number in [3401 + 8 * (cylinder - 1), 3408 + 8 * (cylinder - 1), 300 + cylinder, 200 + cylinder, 261 + 3 * (cylinder - 1)] {
                let code = String(format: "P%04d", number), name = texts.explain(code, vehicle: .escalade)
                try check(name.contains(try Regex("цил\\. \(cylinder)\\b")), name)
            }
        }
        let keys = try String(contentsOfFile: "Native/dtc.tsv", encoding: .utf8).split(separator: "\n").map { $0.prefix { $0 != "\t" } }
        try check(keys.allSatisfy { $0.wholeMatch(of: #/((gm|vag)\/)?[PCBU][0-9A-F]{4}/#) != nil } && Set(keys).count == keys.count, "Malformed or repeated code")
        for code in ["P0300", "P0208", "P3400", "U0140", "C0035", "C0040", "C0045", "C0050"] {
            try check(texts.explain(code, vehicle: .escalade).contains(code + " — "), code)
        }
        // "Low" for "high" is as bad as a wrong cylinder. The borrowed list had both.
        for (place, first) in [("Б1Д1", 130), ("Б1Д2", 136), ("Б1Д3", 142), ("Б2Д1", 150), ("Б2Д2", 156), ("Б2Д3", 162)] {
            for (offset, fault) in ["цепи", "низкое", "высокое", "медленный", "нет активности", "подогрева"].enumerated() {
                let name = texts.explain(String(format: "P%04d", first + offset), vehicle: .escalade)
                try check(name.contains(place) && name.contains(fault), name)
            }
        }
        for (code, words) in ["P2122": "\"D\" — низкий", "P2125": "\"E\" — цепь", "P2133": "\"F\" — высокий", "P0686": "низкий", "P0687": "высокий",
                              "P2444": "включённым", "P2445": "выключенным", "P0011": "опережение", "P0171": "Бедная", "P0172": "Богатая", "P0420": "банк 1", "P0430": "банк 2"] {
            try check(texts.explain(code, vehicle: .escalade).contains(words), texts.explain(code, vehicle: .escalade))
        }
    }

    static func simulated() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("motorgraph-units-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for (vehicle, module) in [(TripVehicle.audiQ3, "Поворотный свет в противотуманках · включено"), (.escalade, "ABS (EBCM)"), (.unspecified, "Коробка")] {
            var folder: URL?
            let text = try await AdapterTools.run(.faults, vehicle: vehicle, simulated: true, root: root, scanner: .automatic,
                                                  scanSeconds: 1, onFolder: { folder = $0 })
            try check(text.contains(module) && text.contains("кодов: "), "Simulated \(vehicle.title): \(text)")
            try check(FileManager.default.fileExists(atPath: folder!.appendingPathComponent("module_faults.csv").path), "Report file")
        }
        do {
            _ = try await AdapterTools.run(.faults, vehicle: .unspecified, simulated: false, root: root, scanner: .automatic,
                                           scanSeconds: 1, onFolder: { _ in })
            throw OBDIssue("FailedCheck: no vehicle")
        } catch { try check(error.localizedDescription.contains("Выберите автомобиль"), error.localizedDescription) }
    }

    static func main() async throws {
        try rawGate()
        try await cadillac()
        try await audi()
        try await refusals()
        try await texts()
        try await simulated()
        print("Fault memory of factory modules, raw-mode filter and code names passed.")
    }
}
