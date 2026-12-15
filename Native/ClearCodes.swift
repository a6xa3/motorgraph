import Foundation

/// SAE J1979 service 04 for every OBD module that answers: saved codes and a standstill check first,
/// one request without retries, then a second reading. The caller opens the link and permits the request.
@MainActor
final class ClearCodes {
    private struct Module: Encodable {
        var mil: Bool?
        var storedCount: Int?
        var readiness: String?
        var stored: [String]?
        var pending: [String]?
        var permanent: [String]?

        var hasCodes: Bool { stored?.isEmpty == false || pending?.isEmpty == false || mil == true || storedCount ?? 0 > 0 }
        /// Another module may lack an optional service, but must not lose one it had before.
        func covers(_ before: Module) -> Bool {
            (before.stored == nil || stored != nil) && (before.pending == nil || pending != nil) && (before.mil == nil || mil != nil)
        }
    }

    private final class Snapshot: Encodable {
        var modules = [String: Module]()
        var errors = [String: String]()

        /// A module answered, but its codes or MIL state could not be decoded.
        func unread(_ ecu: String) -> Bool {
            if let module = modules[ecu], module.stored == nil, module.storedCount ?? 0 > 0 { return true }
            return ["0101", "03", "07"].contains { errors["\(ecu)/\($0)"] != nil }
        }

        /// What a reader must not mistake for "no codes".
        var notes: String {
            var text = ""
            let partial = modules.filter { $0.value.stored == nil || $0.value.pending == nil }.keys.sorted()
            if !partial.isEmpty { text += " Прочитаны не все списки кодов: " + partial.joined(separator: ", ") + "." }
            for ecu in modules.keys.sorted() {
                if let codes = modules[ecu]?.permanent, !codes.isEmpty {
                    text += " Постоянные коды \(ecu): " + codes.joined(separator: ", ") + "."
                }
            }
            return text
        }
    }

    private struct Report: Encodable {
        var status = "not_sent"
        var clearAttempted = false
        let before = Snapshot(), after = Snapshot()
        var acknowledgements = [String: String]()
        var clearReply: String?
        var requestedAt: String?
        var summary: String?
        var adapterRestoreError: String?
        var ackParseError: String?
    }

    private let session: DiagnosticSession
    private let folder: URL
    private let csv: DiagnosticCSV
    private var report = Report()
    private let required: Set<String>
    private var engineCommands = ["ATSH7E0", "ATCRA7E8"]
    // Several modules answer one functional request, so wait the full second for the last of them.
    private let patient = ["ATAT0", "ATSTFF"], quick = ["ATAT1", "ATST64"]

    init(session: DiagnosticSession, folder: URL, vehicle: TripVehicle) throws {
        self.session = session
        self.folder = folder
        // The Q3's engine and gearbox are known from a recorded session. Elsewhere only the engine is certain.
        required = vehicle == .audiQ3 ? ["7E8", "7E9"] : ["7E8"]
        csv = try DiagnosticCSV(folder.appendingPathComponent("conditions.csv"),
                                columns: ["timestamp_utc", "phase", "ecu", "parameter", "value", "unit", "status"])
    }

    private func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        try encoder.encode(report).write(to: folder.appendingPathComponent("clear_report.json"), options: .atomic)
    }

    private func sample(_ phase: String, _ ecu: String, _ channel: OBDChannel,
                        _ value: Double?, _ status: String) throws {
        try csv.write([session.sampleTime(), phase, ecu, channel.name, value.map { String($0) } ?? "", channel.unit, status])
    }

    private func channel(_ pid: Int) throws -> OBDChannel {
        guard let channel = LiveOBD.channels.first(where: { $0.pid == pid }) else {
            throw OBDIssue("Отсутствует стандартный канал \(DiagnosticSession.hex(pid))")
        }
        return channel
    }

    private func value(_ lines: [String], _ ecu: String, _ channel: OBDChannel) throws -> Double {
        try channel.value(DiagnosticSession.body(lines, address: ecu, prefix: [0x41, UInt8(channel.pid)]))
    }

    private func checkStopped(_ required: Set<String>) async throws {
        for pid in [0x0D, 0x0C] {
            let channel = try channel(pid)
            let groups = try DiagnosticSession.groups(await session.lines("01\(DiagnosticSession.hex(pid))"))
            guard required.isSubset(of: groups.keys) else {
                throw OBDIssue("\(channel.name): ответили не все блоки.")
            }
            for (ecu, reply) in groups {
                let lines = try LiveOBD.finalResponse(reply, service: 1, address: ecu)
                let current: Double
                do { current = try value(lines, ecu, channel) }
                catch {
                    if required.contains(ecu) { throw error }
                    try sample("guard", ecu, channel, nil, error.localizedDescription)
                    continue
                }
                try sample("guard", ecu, channel, current, "ok")
                guard current == 0 else {
                    throw OBDIssue("\(ecu): \(channel.name) = \(current) \(channel.unit). Заглушите двигатель, оставьте зажигание включённым.")
                }
            }
        }
    }

    private func snapshot(_ phase: String, into snapshot: Snapshot) async throws {
        let directory = folder.appendingPathComponent(phase)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try await session.configure(quick + engineCommands)
        let lost = try await session.checkEngine(in: directory).lost.filter { $0.hasPrefix("02") }
        guard phase != "before" || lost.isEmpty else {
            throw OBDIssue("Стоп-кадр не сохранён (\(lost.joined(separator: ", "))). Повторите сброс.")
        }
        for pid in [0x0D, 0x0C, 0x30, 0x31, 0x21] {
            let channel = try channel(pid)
            let lines = try await session.lines("01\(DiagnosticSession.hex(pid))")
            let current: Double
            do { current = try value(lines, "7E8", channel) }
            catch {
                try sample(phase, "7E8", channel, nil, error.localizedDescription)
                continue
            }
            try sample(phase, "7E8", channel, current, "ok")
        }
        try await session.configure(DiagnosticSession.broadcast + patient)
        for command in ["0101", "03", "07", "0A"] {
            let response = try await session.lines(command)
            let frames: [String: [String]]
            do { frames = try DiagnosticSession.groups(response) }
            catch {
                snapshot.errors[command] = error.localizedDescription
                continue
            }
            for (ecu, reply) in frames {
                var state = snapshot.modules[ecu] ?? Module()
                let mode: UInt8 = command == "0101" ? 1 : UInt8(command, radix: 16)!
                let lines: [String]
                do { lines = try LiveOBD.finalResponse(reply, service: mode, address: ecu) }
                catch {
                    // Permanent codes survive a clear and nothing depends on them, so a late list must not stop the procedure.
                    guard command == "0A" else { throw error }
                    snapshot.errors["\(ecu)/\(command)"] = error.localizedDescription
                    continue
                }
                do {
                    let payload = try LiveOBD.payload(lines, address: ecu)
                    if payload == [0x7F, mode, 0x11] || payload == [0x7F, mode, 0x12] {
                        // The module does not have this service. The list stays unknown, it is not an error.
                    } else if command == "0101" {
                        let bytes = try DiagnosticSession.body(lines, address: ecu, prefix: [0x41, 1], size: 4)
                        let first = bytes[bytes.startIndex]
                        state.mil = first & 0x80 != 0
                        state.storedCount = Int(first & 0x7F)
                        state.readiness = bytes.dropFirst().map { String(format: "%02x", $0) }.joined(separator: " ")
                    } else {
                        let bytes = try DiagnosticSession.body(lines, address: ecu, prefix: [0x40 + mode])
                        let codes = try DiagnosticSession.codes(bytes)
                        switch mode {
                        case 3: state.stored = codes
                        case 7: state.pending = codes
                        case 10: state.permanent = codes
                        default: break
                        }
                    }
                } catch { snapshot.errors["\(ecu)/\(command)"] = error.localizedDescription }
                snapshot.modules[ecu] = state
            }
        }
    }

    static func acknowledgements(_ lines: [String], expected: Set<String>) throws -> [String: String] {
        var result = Dictionary(uniqueKeysWithValues: expected.map { ($0, "missing") })
        for (ecu, frames) in try DiagnosticSession.groups(lines) {
            do {
                let replies = try frames.map { try LiveOBD.payload([$0], address: ecu) }
                let final = replies.drop(while: { $0 == [0x7F, 4, 0x78] })
                if final.isEmpty {
                    result[ecu] = "pending"
                } else if final.count == 1, let reply = final.first, reply == [0x44] {
                    result[ecu] = "confirmed"
                } else if final.count == 1, let reply = final.first, reply.count == 3, reply.starts(with: [0x7F, 4]) {
                    result[ecu] = "rejected " + reply.map { String(format: "%02X", $0) }.joined(separator: " ")
                } else {
                    result[ecu] = "invalid"
                }
            } catch { result[ecu] = "invalid" }
        }
        return result
    }

    private func verify(_ expected: Set<String>) throws -> String {
        var incomplete = [String](), remaining = [String](), late = ""
        let addresses = expected.union(report.acknowledgements.keys).union(report.after.modules.keys)
        for ecu in addresses.sorted() {
            let ack = report.acknowledgements[ecu] ?? "missing"
            let state = report.after.modules[ecu] ?? Module()
            let readBack = state.covers(report.before.modules[ecu] ?? Module()) && !report.after.unread(ecu)
            if ack == "pending", readBack, state.stored != nil, !state.hasCodes {
                late += " \(ecu) прислал только предварительный ответ, но при повторном чтении кодов нет."
            } else if ack != "confirmed" {
                let reason = ["pending": "только предварительный ответ", "missing": "нет ответа", "invalid": "некорректный ответ",
                              "rejected 7F 04 22": "отказ, включите зажигание полностью и не запускайте двигатель"]
                incomplete.append("\(ecu): \(reason[ack] ?? ack.replacingOccurrences(of: "rejected ", with: "отказ "))")
            }
            guard readBack else {
                incomplete.append("\(ecu): неполное повторное чтение")
                continue
            }
            if state.hasCodes {
                let codes = Set((state.stored ?? []) + (state.pending ?? [])).sorted()
                var detail = codes.isEmpty ? "счётчик DTC \(state.storedCount ?? 0)" : codes.joined(separator: ", ")
                if state.mil == true { detail += ", Check Engine включён" }
                remaining.append("\(ecu): " + detail)
            }
        }
        var summary: String
        if !incomplete.isEmpty {
            summary = "Неполное подтверждение сброса. " + (incomplete + remaining).joined(separator: " · ")
        } else if !remaining.isEmpty {
            report.status = "codes_present"
            summary = "Блоки подтвердили сброс. При повторном чтении: " + remaining.joined(separator: " · ")
        } else {
            report.status = "verified"
            summary = "Сброс подтверждён: " + expected.sorted().joined(separator: ", ")
                + ". Сохранённых и ожидающих ошибок нет, MIL выключена."
            let previous = Set(report.before.modules.values.flatMap { ($0.stored ?? []) + ($0.pending ?? []) }).sorted()
            if !previous.isEmpty { summary += " До сброса: " + previous.joined(separator: ", ") + "." }
        }
        summary += late + report.after.notes
        if report.adapterRestoreError != nil { summary += " Восстановление настроек адаптера не подтверждено." }
        report.summary = summary
        if (try? save()) == nil { summary += " Отчёт не записан на диск." }
        guard report.status == "verified" else { throw OBDIssue(summary) }
        return summary
    }

    func perform() async throws -> String {
        var expected = required
        do {
            engineCommands[0] = "ATSH" + (try await session.selectEngine())
            try await session.configure(engineCommands)
            try await checkStopped(["7E8"])
            try await snapshot("before", into: report.before)
            expected.formUnion(report.before.modules.keys)
            for ecu in required.sorted() {
                guard let state = report.before.modules[ecu], state.stored != nil, state.pending != nil, state.mil != nil else {
                    throw OBDIssue("\(ecu): неполные исходные данные OBD-II.")
                }
            }
            let unread = report.before.modules.keys.filter(report.before.unread).sorted()
            guard unread.isEmpty else {
                throw OBDIssue("Коды прочитаны с ошибкой: \(unread.joined(separator: ", ")). Сброс стёр бы их без записи. Повторите.")
            }
            // Clearing also erases the readiness monitors, so never send it for nothing.
            guard report.before.modules.values.contains(where: \.hasCodes) else {
                let summary = "Сохранённых и ожидающих ошибок нет: \(expected.sorted().joined(separator: ", "))."
                    + " Команда сброса не отправлена, готовность мониторов сохранена." + report.before.notes
                report.summary = summary
                try save()
                return summary
            }
            try await checkStopped(required)
            report.requestedAt = HostInstant.now().utc
            report.clearAttempted = true
            report.status = "unverified"
            try save()
            try Task.checkCancellation()
            let reply = try await session.ask("04")
            report.clearReply = reply
            let lines = try LiveOBD.responseLines(reply)
            do { report.acknowledgements = try Self.acknowledgements(lines, expected: expected) }
            catch {
                let ack = lines == ["NO DATA"] ? "missing" : "invalid"
                report.acknowledgements = Dictionary(uniqueKeysWithValues: expected.map { ($0, ack) })
                report.ackParseError = error.localizedDescription
            }
            try save()
            // The modules erase their memory now. Questions at this moment get lost or postponed.
            try await Task.sleep(for: .seconds(2))
            try await snapshot("after", into: report.after)
            do {
                let identity = try await session.lines("ATWS")
                guard identity.count == 1,
                      identity[0].range(of: #"^ELM327\s+V?\d"#, options: .regularExpression) != nil else {
                    throw OBDIssue("ATWS: " + identity.joined(separator: " / "))
                }
            } catch is CancellationError { throw CancellationError() }
            catch { report.adapterRestoreError = error.localizedDescription }
        } catch {
            let prefix = report.clearAttempted ? "Результат сброса не проверен" : "Команда сброса не отправлена"
            let detail = error is CancellationError ? "Операция остановлена." : error.localizedDescription
            let message = "\(prefix). \(detail)"
            report.summary = message
            try? save()  // A full disk must not hide that the command was sent.
            if error is CancellationError, !report.clearAttempted { throw CancellationError() }
            throw OBDIssue(message)
        }
        return try verify(expected)
    }
}

