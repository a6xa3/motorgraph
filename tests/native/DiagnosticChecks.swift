import Foundation

@MainActor
@main
private enum DiagnosticChecks {
    struct FailedCheck: Error { let message: String; init(_ message: String) { self.message = message } }

    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw FailedCheck(message) }
    }

    static func json(_ directory: URL, _ file: String) throws -> [String: Any] {
        let data = try Data(contentsOf: directory.appendingPathComponent(file))
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FailedCheck(file) }
        return result
    }

    static func checkEngine(_ base: URL) async throws {
        let ecu = SimulatedTransport()
        try await ecu.connect()
        var history = [String]()
        let summary = try await OBDDiagnostics.run(.checkEngine, in: base) { command in
            history.append(command)
            return try await ecu.ask(command)
        }
        try check(summary.contains("Сохранённые коды: P0172") && summary.contains("Ожидающие: 0 · Постоянные: нет данных")
                  && summary.contains("Код, вызвавший стоп-кадр: P0172") && summary.contains("Ошибок чтения: 1 (0A)")
                  && !history.contains("04"), "Сводка и команды штатной диагностики")
        let result = try json(base, "check_engine.json")
        let errors = result["errors"] as? [String: String]
        let frame = result["freeze_frame_0"] as? [String: Any]
        let rpm = frame?["rpm"] as? [String: Any]
        try check(result["stored"] as? [String] == ["P0172"] && result["pending"] as? [String] == [], "Stored/pending")
        try check(result["permanent"] == nil && errors?["0A"] != nil, "NO DATA ошибочно принят за ноль")
        try check(result["mil"] as? Bool == true && rpm?["value"] as? Double == 1024 && rpm?["unit"] as? String == "rpm",
                  "Неверные данные стоп-кадра")
        let incomplete = base.appendingPathComponent("incomplete")
        let incompleteSummary = try await OBDDiagnostics.run(.checkEngine, in: incomplete) { command in
            switch command {
            case "03": return "7E8 04 43 02 04 20\r>" // ECU announces two codes but supplies one.
            case "07": return "7E8 03 7F 07 78\r7E8 04 47 01 04 20\r>"
            case "0A": return "7E8 04 4A 01 C1 00\r>"
            case "020200": return "7E8 05 42 02 00 00 00\r>"
            default: return try await ecu.ask(command)
            }
        }
        try check(incompleteSummary.contains("Сохранённые коды: нет данных")
                  && incompleteSummary.contains("Ожидающие: P0420 · Постоянные: U0100")
                  && incompleteSummary.contains("Ошибок чтения: 1 (03)") && !incompleteSummary.contains("стоп-кадр"),
                  "Частичный список, подтверждённые коды или отсутствие стоп-кадра отражены неверно")
        let interrupted = base.appendingPathComponent("interrupted")
        history = []
        do {
            _ = try await OBDDiagnostics.run(.checkEngine, in: interrupted) { command in
                history.append(command)
                if command == "07" { throw OBDIssue("timeout") }
                if command == "03" { return "7E9 04 43 01 04 20\r>" }
                return try await ecu.ask(command)
            }
            throw FailedCheck("Таймаут был пропущен")
        } catch is OBDIssue {}
        let partial = try json(interrupted, "check_engine.json")
        try check(history.last == "07" && partial["stored"] == nil && partial["interrupted"] != nil,
                  "Таймаут породил новые запросы или чужой код был принят")
        try check((partial["errors"] as? [String: String])?["03"] != nil, "Адрес чужого блока не проверен")
        let pending = base.appendingPathComponent("pending")
        history = []
        do {
            _ = try await OBDDiagnostics.run(.checkEngine, in: pending) { command in
                history.append(command)
                if command == "03" { return "7E8 03 7F 03 78\r>" }
                return try await ecu.ask(command)
            }
            throw FailedCheck("Опрос продолжился без окончательного ответа на 03")
        } catch is OBDIssue {}
        let stopped = try json(pending, "check_engine.json")
        try check(history.last == "03" && stopped["interrupted"] != nil && stopped["stored"] == nil
                  && stopped["mil"] as? Bool == true, "Неполный ответ принят за результат или потеряна часть отчёта")

        // The owner's stop is not a failure of the car. A timeout is.
        for (name, error) in [("stop", CancellationError() as Error), ("silence", OBDIssue("timeout"))] {
            for action in [OBDDiagnosticAction.checkEngine, .modules(vehicle: .audiQ3)] {
                do {
                    _ = try await OBDDiagnostics.run(action, in: base.appendingPathComponent(name)) { command in
                        if command == "03" { throw error }
                        return try await ecu.ask(command)
                    }
                    throw FailedCheck("Опрос продолжился: " + name)
                } catch let thrown where type(of: thrown) == type(of: error) {}
            }
            let reason = try json(base.appendingPathComponent(name), "check_engine.json")["interrupted"] as? String
            try check(reason == (name == "stop" ? "Операция остановлена." : "timeout"), "Причина остановки: \(reason ?? "нет")")
            let rows = try String(contentsOf: base.appendingPathComponent(name + "/modules.csv"), encoding: .utf8)
                .split(whereSeparator: \.isNewline).filter { $0.contains(",03,") }
            try check(rows.count == (name == "stop" ? 0 : 1), "Строки запроса 03 в modules.csv: \(rows)")
        }
        ecu.close()
    }

    static func modules(_ base: URL) async throws {
        for vehicle in [TripVehicle.audiQ3, .escalade] {
            let ecu = SimulatedTransport(vehicle: vehicle)
            try await ecu.connect()
            var history = [String]()
            let folder = base.appendingPathComponent(vehicle.rawValue)
            let summary = try await OBDDiagnostics.run(.modules(vehicle: vehicle), in: folder,
                                                       simulation: true, sampleTime: { "WIRE_TIME" }) { command in
                history.append(command)
                return try await ecu.ask(command)
            }
            let csv = try String(contentsOf: folder.appendingPathComponent("modules.csv"), encoding: .utf8)
            try check(summary.contains("7E8, 7E9") && !history.contains("04"), "Опрос доступных адресов")
            try check(csv.contains("WIRE_TIME,7E8,03,stored,P0172,,ok") && csv.contains("WIRE_TIME,7E9,03,stored,0 DTC,,ok"),
                      "Разделение ответов двигателя и коробки в CSV")
            try check(csv.contains("WIRE_TIME,7E8,0A,permanent,,,") && !csv.contains("7E8,0A,permanent,0 DTC"),
                      "Неподдерживаемый сервис был записан как отсутствие ошибок")
            if vehicle == .escalade {
                try check(summary.contains("симуляция") && summary.contains("SIM-E92-ENGINE, SIM-E92-SYSTEM")
                          && summary.contains("00112233, AABBCCDD"), "Сводка нескольких CALID и CVN")
                try check(csv.contains("WIRE_TIME,7E8,0904,calibration_id_2,SIM-E92-SYSTEM,,simulation")
                          && csv.contains("WIRE_TIME,7E8,0906,cvn_1,00112233,,simulation"), "Образец калибровок в CSV")
                try check(history.filter { $0.hasPrefix("09") } == ["0900", "0904", "0906"]
                          && !csv.contains("7E9,09"), "Идентификация отправлена лишним блокам или запрос VIN")
                let i = history.firstIndex(of: "0900")!
                try check(Array(history[(i - 2)..<i]) == ["ATSH7E0", "ATCRA7E8"], "Неверная адресация идентификации")
            } else {
                try check(!history.contains(where: { $0.hasPrefix("09") }), "Изменились запросы профиля Audi")
            }
            ecu.close()
        }
        let ecu = SimulatedTransport()
        try await ecu.connect()
        var sent = [String]()
        do {
            _ = try await OBDDiagnostics.run(.modules(vehicle: .escalade), in: base.appendingPathComponent("moving")) { command in
                sent.append(command)
                if command == "010D" { return "7E8 03 41 0D 01\r>" }
                return try await ecu.ask(command)
            }
            throw FailedCheck("Скан блоков в движении")
        } catch is OBDIssue {}
        try check(sent.last == "010D" && !sent.contains("ATSH7DF"), "Инвентаризация при движении")
        for broadcast in [true, false] {
            sent = []
            let folder = base.appendingPathComponent(broadcast ? "pendingBroadcast" : "pendingModule")
            do {
                _ = try await OBDDiagnostics.run(.modules(vehicle: .audiQ3), in: folder) { command in
                    sent.append(command)
                    if broadcast && command == "0100" && sent.contains("ATCM7F8") {
                        return "7E8 06 41 00 00 00 00 00\r7E9 03 7F 01 78\r>"
                    }
                    if !broadcast && command == "03" && sent.contains("ATCRA7E9") {
                        return "7E9 03 7F 03 78\r>"
                    }
                    return try await ecu.ask(command)
                }
                throw FailedCheck("Пропущен отложенный ответ второго блока")
            } catch let error as OBDIssue {
                try check(error.localizedDescription.contains("7E9") && sent.last == (broadcast ? "0100" : "03"),
                          "Не остановились на отложенном ответе 7E9")
            }
            if !broadcast {
                let csv = try String(contentsOf: folder.appendingPathComponent("modules.csv"), encoding: .utf8)
                try check(csv.contains(",7E9,03,stored,,,ЭБУ 7E9"), "Потеряна ошибка в отчёте опроса")
            }
        }
        ecu.close()
    }

    static func calibration(_ base: URL) async throws {
        let ecu = SimulatedTransport(vehicle: .escalade)
        try await ecu.connect()
        defer { ecu.close() }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        for scenario in ["functional", "unsupported", "foreign", "mixed", "truncated", "count", "pendingThenOK", "pending", "timeout"] {
            var history = [String]()
            let session = DiagnosticSession(ask: { command in
                history.append(command)
                switch (scenario, command) {
                case ("functional", "0900") where !history.contains("ATSH7DF"): return "NO DATA\r>"
                case ("unsupported", "0900"): return "7E8 06 49 00 04 00 00 00\r>" // CVN only
                case ("foreign", "0900"): return "7E9 06 49 00 14 00 00 00\r>"
                case ("mixed", "0904"):
                    let reply = try await ecu.ask(command)
                    return reply.replacingOccurrences(of: "7E8 21", with: "7E9 21")
                case ("truncated", "0904"): return "7E8 10 13 49 04 01 41 42 43\r>"
                case ("count", "0906"): return "7E8 07 49 06 02 00 11 22 33\r>"
                case ("pendingThenOK", "0906"): return "7E8 03 7F 09 78\r" + (try await ecu.ask(command))
                case ("pending", "0904"): return "7E8 03 7F 09 78\r>"
                case ("timeout", "0904"): throw OBDIssue("timeout")
                default: return try await ecu.ask(command)
                }
            }, sampleTime: { "WIRE_TIME" })
            let file = base.appendingPathComponent(scenario + ".csv")
            let writer = try DiagnosticCSV(file, columns: ["timestamp_utc", "ecu", "command", "parameter", "value", "unit", "status"])
            let summary: String
            do { summary = try await session.engineCalibration(csv: writer, simulation: false) }
            catch let failure as OBDIssue where ["pending", "timeout"].contains(scenario) {
                try check(history.last == "0904", "После прерванного запроса отправлена новая команда: \(failure)")
                continue
            }
            let csv = try String(contentsOf: file, encoding: .utf8)
            switch scenario {
            case "functional":
                try check(history == ["ATSH7E0", "ATCRA7E8", "0900", "ATSH7DF", "ATCRA7E8", "0900", "0904", "0906"]
                          && summary.contains("7DF → 7E8") && csv.contains("cvn_2,AABBCCDD,,ok"),
                          "После NO DATA не использован защищённый функциональный адрес двигателя")
            case "unsupported":
                try check(!history.contains("0904") && summary.contains("CALID · ЭБУ не объявил")
                          && csv.contains(",cvn_1,00112233,,ok"), "Карта поддержки Mode 09 проигнорирована")
            case "foreign": try check(history.last == "0900" && !history.contains("ATSH7DF") && !csv.contains(",,ok"),
                                      "Поддержка взята из чужого ответа или повторно опрошена")
            case "mixed", "truncated":
                try check(!csv.contains("calibration_id_1") && csv.contains(",0904,calibration_id,,,"), "Принят неполный CALID")
            case "count": try check(csv.contains(",0906,cvn,,,") && !csv.contains("cvn_1"), "Некорректное число CVN")
            case "pendingThenOK": try check(csv.contains(",cvn_1,00112233,,ok"), "Потерян финальный ответ после 78")
            default: throw FailedCheck("Не остановлен запрос " + scenario)
            }
        }
        var malformed: [UInt8] = [1, 0x41, 0, 0x42]
        malformed += Array(repeating: 0, count: 13)
        do {
            _ = try DiagnosticSession.calibrationRecords(malformed[...], infoType: 4)
            throw FailedCheck("Принят CALID с нулём внутри")
        } catch is OBDIssue {}
    }

    static func automaticCalibration(_ base: URL) async throws {
        let ecu = SimulatedTransport(vehicle: .escalade)
        try await ecu.connect()
        defer { ecu.close() }
        let normal = ["0900", "0904", "0906"]
        let fallback = ["0900", "ATSH7DF", "ATCRA7E8"] + normal
        let restore = ["ATSH7E0", "ATCRA7E8"]
        let stops = ["pending", "wrongFinal", "timeout", "boundary", "filter", "restore", "cancelled", "writer"]
        for scenario in ["physical", "functional", "alreadyFunctional", "unavailable", "partial", "unsupported"] + stops {
            let address = ["alreadyFunctional", "unavailable"].contains(scenario) ? "7DF" : "7E0"
            _ = try await ecu.ask("ATWS")
            _ = try await ecu.ask("ATSH" + address)
            if address == "7DF" { _ = try await ecu.ask("ATCRA7E8") }
            var history = [String](), updates = [EngineCalibration]()
            let session = DiagnosticSession(ask: { command in
                history.append(command)
                if command == "0900", history.count == 1, scenario == "functional" || stops.contains(scenario) {
                    return "0900\rNO DATA\r>"
                }
                switch (scenario, command) {
                case ("physical", "0904"): return "09 04\r" + (try await ecu.ask(command))
                case ("unavailable", "0900"): return "NO DATA\r>"
                case ("unsupported", "0900"): return "7E8 06 49 00 04 00 00 00\r>"
                case ("partial", "0906"): return "7E8 07 49 06 02 00 11 22 33\r>"
                case ("pending", "0906"): return "7E8 03 7F 09 78\r>"
                case ("wrongFinal", "0906"): return "7E8 03 7F 09 78\r7E8 06 49 00 14 00 00 00\r>"
                case ("timeout", "0906"): throw OBDIssue("timeout")
                case ("cancelled", "0906"): throw CancellationError()
                case ("boundary", "0906"): return "NO DATA\r>NO DATA\r>"
                case ("filter", "ATCRA7E8"): return "?\r>"
                case ("restore", "ATCRA7E8") where history.count > fallback.count: return "?\r>"
                default: return try await ecu.ask(command)
                }
            }, sampleTime: { "WIRE_TIME" })
            var stopped = false
            do {
                try await session.readCalibration(requestAddress: address) { info in
                    updates.append(info)
                    if scenario == "writer", !info.calids.isEmpty { throw FailedCheck("Не удалось сохранить снимок") }
                }
            } catch {
                guard stops.contains(scenario) else { throw error }
                stopped = true
            }
            guard let last = updates.last else { throw FailedCheck("Нет снимка Mode 09: " + scenario) }
            try check(stopped == stops.contains(scenario), "Остановка сеанса: " + scenario)
            let decoded = try JSONDecoder().decode(EngineCalibration.self, from: JSONEncoder().encode(last))
            try check(decoded == last, "Потеря данных при записи CALID и CVN")
            switch scenario {
            case "physical", "functional", "alreadyFunctional", "restore":
                let retry = scenario == "functional" || scenario == "restore"
                try check(history == (retry ? fallback + restore : normal) && updates.count == 3
                          && last.requestAddress == (retry ? "7DF" : address) && last.mask == 0x14000000
                          && last.calids == ["SIM-E92-ENGINE", "SIM-E92-SYSTEM"] && last.cvns == ["00112233", "AABBCCDD"]
                          && last.errors.isEmpty && updates[1].summary(simulation: false).contains("CVN · нет данных"),
                          "Идентификация на настроенном адаптере: " + scenario)
            case "unavailable", "filter":
                try check(history == (scenario == "filter" ? Array(fallback.prefix(3)) : ["0900"])
                          && last.mask == nil && last.errors["0900"] != nil, "Запросы без карты поддержки")
            case "unsupported":
                try check(history == ["0900", "0906"] && last.errors["0904"] != nil && last.cvns.count == 2,
                          "Запрошен необъявленный параметр")
            case "cancelled":
                try check(history == fallback && updates.count == 2 && last.calids.count == 2 && last.errors.isEmpty,
                          "Остановка записана как ошибка ЭБУ: \(last.errors)")
            case "writer":
                try check(history == Array(fallback.dropLast()) && last.calids.count == 2, "Опрос продолжился без записи")
            default:
                try check(history == (scenario == "partial" ? normal : fallback) && last.calids.count == 2
                          && last.cvns.isEmpty && last.errors["0906"] != nil, "Потерян частичный результат: " + scenario)
            }
        }

        for (index, action) in [OBDDiagnosticAction.checkEngine, .modules(vehicle: .audiQ3), .modules(vehicle: .escalade)].enumerated() {
            let folder = base.appendingPathComponent(String(index))
            var history = [String](), updates = [EngineCalibration]()
            let report = try await OBDDiagnostics.run(action, in: folder, simulation: true, onCalibration: { updates.append($0) }) { command in
                history.append(command)
                return try await ecu.ask(command)
            }
            try check(history.filter { $0.hasPrefix("09") } == normal && updates.count == 3
                      && report.contains("CALID · SIM-E92-ENGINE") && report.contains("CVN · 00112233"),
                      "Повторная идентификация или пропуск калибровок в отчёте \(index)")
        }

        // Misfires and EVAP have not finished. The O2 heater has not either, but this car does not have that check.
        try check(DiagnosticSession.unfinishedMonitors([0x81, 0x17, 0x25, 0x44]) == ["пропуски зажигания", "EVAP"],
                  "Самопроверки по PID 01")
        try check(DiagnosticSession.unfinishedMonitors([0, 0x07, 0x25, 0]) == [] && DiagnosticSession.unfinishedMonitors([0, 0x0F, 0x25, 0]) == nil,
                  "У дизеля другие самопроверки")
        let audi = SimulatedTransport()
        try await audi.connect()
        defer { audi.close() }
        var commands = [String]()
        let report = try await OBDDiagnostics.run(.checkEngine, in: base.appendingPathComponent("noMode09"),
                                                    simulation: true, onCalibration: { _ in }) { command in
            commands.append(command)
            return try await audi.ask(command)
        }
        try check(report.contains("CALID / CVN недоступны") && report.contains("P0172")
                  && commands.joined(separator: " ").contains("0900 ATSH7DF ATCRA7E8 0900 ATSH7E0 ATCRA7E8 0101"),
                  "Отсутствие Mode 09 не должно мешать штатному чтению кодов")
    }

    static func clear(_ base: URL) async throws {
        // Without the owner's confirmation nothing is opened, so no command can be sent.
        do {
            _ = try await AdapterTools.run(.clear, vehicle: .escalade, simulated: false, root: base,
                                           scanner: .automatic, scanSeconds: 1, onFolder: { _ in })
            throw FailedCheck("Сброс без подтверждения")
        } catch let error as OBDIssue { try check(error.localizedDescription.contains("подтвердите"), "Отказ: \(error)") }
        try check(!FileManager.default.fileExists(atPath: base.path), "Сеанс начат без подтверждения")
        for vehicle in [TripVehicle.audiQ3, .escalade] {
            let summary = try await AdapterTools.run(.clear, vehicle: vehicle, simulated: true, root: base,
                                                     scanner: .automatic, scanSeconds: 1, onFolder: { _ in })
            try check(summary.contains("Сброс подтверждён") && summary.contains("До сброса: P0172"), "\(vehicle): \(summary)")
        }

        // Audi answers from 7E8 and 7E9, a GM truck from 7E8 and 7EA. Only the engine is certain to have every service.
        let audi = ["normal", "running", "missingGuard", "missingACK", "timeout", "remaining", "nothing", "permanentOnly",
                    "freezeFrameLost", "pendingRead", "lateACK", "only7DF", "refused", "freezeFrameGap", "damagedACK",
                    "folderLost"]
        let gm = ["gm normal", "gm engineOnly", "gm noPending", "gm moving", "gm lostAfter", "gm engineNoPending",
                  "gm cutStored", "gm cutPending", "gm unsupported", "gm countOnly", "gm lateSpeed", "gm silentPending",
                  "gm latePermanent"]
        for scenario in audi + gm {
            let isGM = scenario.hasPrefix("gm")
            let ecu = SimulatedTransport(vehicle: isGM ? .escalade : .audiQ3, engineOff: scenario != "running")
            ecu.gate.allowClearOnce()
            try await ecu.connect()
            var sent = [String]()
            let folder = base.appendingPathComponent(scenario)
            let clean = ["nothing", "permanentOnly", "gm cutPending"].contains(scenario)
            let succeeds = ["normal", "gm normal", "gm engineOnly", "gm noPending", "gm unsupported", "nothing", "permanentOnly",
                            "pendingRead", "lateACK", "only7DF", "gm latePermanent"].contains(scenario)
            do {
                let summary = try await OBDDiagnostics.run(.clear(vehicle: isGM ? .escalade : .audiQ3), in: folder, onCalibration: { _ in
                    throw FailedCheck("Идентификация при сбросе")
                }) { command in
                    sent.append(command)
                    let cleared = sent.contains("04"), functional = sent.last { $0.hasPrefix("ATSH") } == "ATSH7DF"
                    if scenario == "missingGuard" && sent.contains("ATSTFF") && command == "010D" { return "7E8 03 41 0D 00\r>" }
                    if scenario == "timeout", command == "04" { throw OBDIssue("timeout") }
                    if scenario == "refused", command == "04" { return "7E8 03 7F 04 22\r7E9 03 7F 04 22\r>" }
                    if scenario == "only7DF", !functional, !command.hasPrefix("AT") { return "NO DATA\r>" }
                    if scenario == "freezeFrameLost", command == "020200" { return "CAN ERROR\r>" }
                    if scenario == "freezeFrameGap", command == "020000" { return "NO DATA\r>" }
                    if scenario == "permanentOnly", command == "0A" { return "7E8 04 4A 01 04 20\r>" }
                    var reply = try await ecu.ask(command)
                    if isGM { reply = reply.replacingOccurrences(of: "7E9", with: "7EA") }
                    if scenario == "damagedACK", command == "04" { return "7E8 01 44\r7E9 01 44\rCAN ERROR\r>" }
                    if scenario == "folderLost", command == "04" { try FileManager.default.removeItem(at: folder) }
                    if scenario == "missingACK", command == "04" { return "7E8 01 44\r>" }
                    if scenario == "lateACK", command == "04" { return "7E9 01 44\r7E8 03 7F 04 78\r>" }
                    if scenario == "pendingRead", command == "03" { return "7E8 03 7F 03 78\r" + reply }
                    if scenario == "remaining", cleared, command == "03" {
                        return reply.replacingOccurrences(of: "7E8 02 43 00", with: "7E8 04 43 01 04 20")
                    }
                    if clean {
                        if command == "03" { return reply.replacingOccurrences(of: "7E8 04 43 01 01 72", with: "7E8 02 43 00") }
                        if command == "0101" { return reply.replacingOccurrences(of: "41 01 81", with: "41 01 00") }
                    }
                    guard isGM else { return reply }
                    if scenario == "gm moving", sent.contains("ATSTFF"), command == "010D" { return "7E8 03 41 0D 00\r7EA 03 41 0D 05\r>" }
                    if scenario == "gm engineNoPending", command == "07" { return "7E8 03 7F 07 11\r>" }
                    if scenario == "gm lateSpeed", sent.contains("ATSTFF"), command == "010D" {
                        return "7E8 03 41 0D 00\r7EA 03 7F 01 78\r7EA 03 41 0D 05\r>"
                    }
                    if scenario == "gm latePermanent", functional, command == "0A" { return "7E8 02 4A 00\r7EA 03 7F 0A 78\r>" }
                    if scenario == "gm silentPending", command == "04" { return "7E8 01 44\r7EA 03 7F 04 78\r>" }
                    if scenario == "gm countOnly", functional, command == "0101" {
                        return reply.replacingOccurrences(of: "7EA 06 41 01 00", with: "7EA 06 41 01 02")
                    }
                    if scenario == "gm cutStored", functional, command == "03" {
                        return reply.replacingOccurrences(of: "7EA 02 43 00", with: "7EA 10 08 43 03 07 00 07 41")
                    }
                    if scenario == "gm cutPending", functional, command == "07" {
                        return reply.replacingOccurrences(of: "7EA 02 47 00", with: "7EA 10 08 47 03 07 16 07 41")
                    }
                    if scenario == "gm unsupported", functional, ["07", "010C"].contains(command) {
                        return reply.split(separator: "\r").map { line in
                            line.hasPrefix("7EA") ? "7EA 03 7F " + (command == "07" ? "07 11" : "01 12") : String(line)
                        }.joined(separator: "\r")
                    }
                    let drop = ["gm engineOnly", "gm silentPending"].contains(scenario) || (scenario == "gm countOnly" && command == "03")
                        || (scenario == "gm noPending" && command == "07")
                        || (scenario == "gm lostAfter" && cleared && command == "03")
                    guard drop, functional else { return reply }
                    let rest = reply.split(separator: "\r").filter { !$0.hasPrefix("7EA") }.joined(separator: "\r")
                    return rest == ">" ? "NO DATA\r>" : rest
                }
                try check(succeeds, "Ложно подтверждён сброс \(scenario)")
                try check(summary.contains(clean ? "не отправлена" : "Сброс подтверждён"), "Сводка \(scenario): \(summary)")
                let note = ["permanentOnly": "Постоянные коды 7E8: P0420", "lateACK": "7E8 прислал только предварительный ответ",
                            "gm noPending": "Прочитаны не все списки кодов: 7EA", "gm unsupported": "Прочитаны не все списки кодов: 7EA"]
                if let text = note[scenario] { try check(summary.contains(text), "Умолчание \(scenario): \(summary)") }
            } catch let error as OBDIssue {
                try check(!succeeds, "Отклонён сброс \(scenario): \(error.localizedDescription)")
                let reason = ["refused": "включите зажигание полностью", "damagedACK": "7E8: некорректный ответ",
                              "gm silentPending": "7EA: только предварительный ответ", "folderLost": "Результат сброса не проверен"]
                if let text = reason[scenario] {
                    try check(error.localizedDescription.contains(text), "Причина \(scenario): \(error.localizedDescription)")
                }
            }
            if scenario == "folderLost" { ecu.close(); continue }
            let report = try json(folder, "clear_report.json")
            let attempted = !clean && !["running", "missingGuard", "gm moving", "gm engineNoPending", "gm cutStored",
                                        "freezeFrameLost", "freezeFrameGap", "gm countOnly", "gm lateSpeed"].contains(scenario)
            let expected = ["remaining": "codes_present", "timeout": "unverified", "missingACK": "unverified", "refused": "unverified", "damagedACK": "unverified",
                            "gm silentPending": "unverified", "gm lostAfter": "unverified"]
            try check(report["clear_attempted"] as? Bool == attempted
                      && report["status"] as? String == (attempted ? expected[scenario] ?? "verified" : "not_sent"),
                      "Статус \(scenario) — \(report)")
            try check(sent.filter { $0 == "04" }.count == (attempted ? 1 : 0), "Повтор/преждевременная команда \(scenario)")
            if scenario == "timeout" { try check(sent.last == "04", "Запрос после таймаута") }
            let before = try? json(folder, "before/check_engine.json")
            if attempted { try check(before?["stored"] as? [String] == ["P0172"], "Нет снимка до сброса \(scenario)") }
            if scenario == "normal" || scenario == "gm normal" {
                try check(report["acknowledgements"] as? [String: String] == ["7E8": "confirmed", isGM ? "7EA" : "7E9": "confirmed"],
                          "Потеря подтверждения после 7F 04 78")
                try check(json(folder, "after/check_engine.json")["stored"] as? [String] == [], "Снимок после")
            }
            ecu.close()
        }

        // Stop pressed after the request went out: the owner must learn that the codes may be gone.
        let model = AdapterPanelModel(options: try .parse(["gui", "--simulate", "--output", base.appendingPathComponent("stop").path]))
        model.run(.clear, vehicle: .escalade, confirmed: true)
        while model.busy, model.folder.flatMap({ try? json($0, "clear_report.json") })?["clear_reply"] == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        model.stop()
        while model.busy { try await Task.sleep(for: .milliseconds(20)) }
        try check(model.output.contains("Результат сброса не проверен"), "Остановка после отправки: \(model.output)")
    }

    static func main() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("motorgraph-diag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try await checkEngine(base.appendingPathComponent("check"))
        let csv = base.appendingPathComponent("messages.csv")
        try DiagnosticCSV(csv, columns: ["error"]).write(["A\nB", "C\rD", "E,F", "G\"H"])
        let escaped = try String(contentsOf: csv, encoding: .utf8)
        try check(escaped == "error\r\n\"A\nB\",\"C\rD\",\"E,F\",\"G\"\"H\"\r\n", "Переносы и кавычки в CSV")
        try await modules(base.appendingPathComponent("modules"))
        try await calibration(base.appendingPathComponent("calibration"))
        try await automaticCalibration(base.appendingPathComponent("auto"))
        try await clear(base.appendingPathComponent("clear"))
        print("Нативная диагностика, инвентаризация Audi и Cadillac, проверки ограничений и результатов сброса пройдены.")
    }
}

