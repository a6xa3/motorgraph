import Foundation

private enum End: Error { case complete, timeout }
private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(message) }
}

// Synthetic parked V8. The mask and payloads are independent of the logger's
// channel definitions. No values here are measurements from a Cadillac.
private let sensors: [Int: (bytes: [UInt8], value: Double)] = [
    0x06: ([0x70], -12.5), 0x07: ([0x84], 3.125),
    0x08: ([0x90], 12.5), 0x09: ([0x78], -6.25),
    0x0C: ([0x0B, 0xB8], 750), 0x0D: ([0], 0),
    0x59: ([0x01, 0xF4], 5000), 0x5C: ([0x82], 90)
]
private let setup = ["ATI", "ATWS", "ATE0", "ATL0", "ATS1", "ATH1", "ATSP6", "ATCAF1", "ATSH7E0"]

private func setupReply(_ command: String) -> String {
    command == "ATI" || command == "ATWS" ? "ELM327 v1.5\r>" : "OK\r>"
}

private func cycleCount(_ cylinder: Int) -> Int { cylinder == 8 ? 513 : cylinder - 1 }
private func historicalCount(_ cylinder: Int) -> Int { 300 + cylinder }

private func pidList(_ command: String) throws -> [Int] {
    var text = command.prefix { $0 != " " }.dropFirst(2)
    var result: [Int] = []
    while !text.isEmpty {
        guard text.count >= 2, let pid = Int(text.prefix(2), radix: 16) else { throw Failure(command) }
        result.append(pid)
        text = text.dropFirst(2)
    }
    return result
}

private struct V8Fixture {
    var compact = false

    mutating func reply(_ wire: String) throws -> String {
        if wire == "ATS0" { compact = true; return "OK\r>" }
        let query = String(wire.prefix { $0 != " " })
        let frames: [[UInt8]]
        switch query {
        case "0100":
            frames = [[0x06, 0x41, 0x00, 0x07, 0x98, 0, 1]]
        case "0120":
            frames = [[0x06, 0x41, 0x20, 0, 0, 0, 1]]
        case "0140":
            frames = [[0x06, 0x41, 0x40, 0, 0, 0, 0x90]]
        case "0600", "0620", "0640", "0660", "0680":
            frames = [[0x06, 0x46, UInt8(query.suffix(2), radix: 16)!, 0, 0, 0, 1]]
        case "06A0":
            frames = [[0x06, 0x46, 0xA0, 0x7F, 0x80, 0, 0]]
        case "06A2"..."06A9":
            let mid = UInt8(query.suffix(2), radix: 16)!
            let value = cycleCount(Int(mid) - 0xA1)
            let average = historicalCount(Int(mid) - 0xA1)
            frames = [[0x10, 0x13, 0x46, mid, 0x0B, 0x24, UInt8(average >> 8), UInt8(average & 255)],
                      [0x21, 0, 0, 0xFF, 0xFF, mid, 0x0C, 0x24],
                      [0x22, UInt8(value >> 8), UInt8(value & 255), 0, 0, 0xFF, 0xFF]]
        default:
            guard query.hasPrefix("01") else { throw Failure("Unexpected command \(wire)") }
            var body: [UInt8] = [0x41]
            for pid in try pidList(query) {
                guard let sensor = sensors[pid] else { throw Failure("Polled an undeclared sensor \(pid)") }
                body.append(UInt8(pid))
                body += sensor.bytes
            }
            try check(body.count <= 7, "Unexpected multi-frame request")
            frames = [[UInt8(body.count)] + body]
        }
        let separator = compact ? "" : " "
        return frames.map { frame in
            (["7E8"] + frame.map { String(format: "%02X", $0) }).joined(separator: separator)
        }.joined(separator: "\r") + "\r>"
    }
}

@main
@MainActor
private enum EscaladeChecks {
    struct Raw: Decodable {
        let exchange_id: Int
        let sent_at, received_at, command, response: String
    }

    static func main() async throws {
        for fallback in [false, true] { try await recordAndReopen(fallback: fallback) }
        let missing: String? = "NO DATA\r>"
        let wrong: String? = "7E9 06 41 00 07 98 00 00\r>"
        let rejected: String? = "?\r>"
        for result in [wrong, "7E8 03 7F 01 11\r>", "NO DATA", nil] as [String?] {
            try await stops(after: [("0100", result)])
        }
        try await stops(after: [("0100", missing), ("ATSH7DF", rejected)])
        try await stops(after: [("0100", missing), ("ATSH7DF", "OK\r>"), ("ATCRA7E8", rejected)])
        for result in [wrong, missing, nil] {
            try await stops(after: [("0100", missing), ("ATSH7DF", "OK\r>"),
                                    ("ATCRA7E8", "OK\r>"), ("0100", result)])
        }
        try await stops(after: [("0100", "7E8 06 41 00 07 98 00 01\r>"), ("0120", missing)],
                        confirmed: ["7E0"])
    }

    static func stops(after replies: [(String, String?)], confirmed: [String] = []) async throws {
        let script = setup.map { ($0, Optional(setupReply($0))) } + replies
        var sent: [String] = []
        var addresses: [String] = []
        do {
            try await LiveOBD.run(requireStationaryAtStart: true, onEngineAddress: { addresses.append($0) }, ask: { command in
                let index = sent.count
                sent.append(command)
                guard index < script.count, command == script[index].0 else { throw Failure("Unexpected command \(sent)") }
                guard let reply = script[index].1 else { throw End.timeout }
                return reply
            }, onPacket: { _ in throw Failure("Published measurements without ECU confirmation") })
            throw Failure("Unexpected successful probe")
        } catch let failure as Failure { throw failure }
        catch {}
        try check(sent == script.map(\.0), "Address probe continued or stopped early")
        try check(addresses == confirmed, "Published an unconfirmed address")
    }

    static func recordAndReopen(fallback: Bool) async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let writer = try LiveRecording(root: base)
        defer { writer.close() }
        var ecu = V8Fixture()
        let receiver = ELMFastReader()
        var history: [(command: String, reply: String)] = []
        var receipt: LiveRecording.RecordedExchange?
        var addresses: [String] = []
        let expectedPrefix = setup + (fallback ? ["0100", "ATSH7DF", "ATCRA7E8"] : []) + ["0100", "0120", "0140", "010D"]
        do {
            try await LiveOBD.run(requireStationaryAtStart: true, onEngineAddress: {
                addresses.append($0)
                try writer.setEngineAddress($0)
            },
                                  onSupported: { try writer.setSupportedMode01($0) }, ask: { query in
                receipt = nil
                return try await receiver.ask(query) { wire in
                    let i = history.count
                    guard i < 1500 else { throw Failure("Missing cylinder 8") }
                    if i < expectedPrefix.count { try check(wire == expectedPrefix[i], "Unexpected route at \(i): \(wire)") }
                    let answer: String
                    if i < setup.count { answer = setupReply(wire) }
                    else if fallback && i == setup.count { answer = "NO DATA\r>" }
                    else if fallback && (wire == "ATSH7DF" || wire == "ATCRA7E8") { answer = "OK\r>" }
                    else { answer = try ecu.reply(wire) }
                    let now = HostInstant.now()
                    let timing = OBDExchangeTime(sent: now, firstByte: now, received: now, finished: now)
                    receipt = try writer.exchange(wire, answer, nil, timing: timing)
                    history.append((wire, answer))
                    return answer
                }
            }, onPacket: { packet in
                receiver.didDecode(packet)
                try check(packet.allSatisfy { $0.status == "ok" }, "Bad synthetic V8 sample")
                _ = try writer.record(packet, exchange: receipt)
                if packet.contains(where: { $0.pid == 0x06A9 }) { throw End.complete }
            })
        } catch End.complete {}
        writer.close()
        try check(addresses == [fallback ? "7DF" : "7E0"], "Reported address: \(addresses)")
        let metadata = try Data(contentsOf: writer.folder.appendingPathComponent("meta.json"))
        let meta = try JSONSerialization.jsonObject(with: metadata) as? [String: Any]
        try check(meta?["obd_request_id"] as? String == addresses[0] && meta?["obd_response_id"] as? String == "7E8",
                  "Session metadata lost the confirmed addressing")
        try check(history.contains { $0.command.hasPrefix("010C59 ") }, "Absolute rail pressure missing from fast queries")
        let csvFile = writer.folder.appendingPathComponent("measurements.csv")
        let trip = try TripData.load(csvFile)
        let rawText = try String(contentsOf: writer.folder.appendingPathComponent("raw.jsonl"), encoding: .utf8)
        let raw = try rawText.split(separator: "\n").map { try JSONDecoder().decode(Raw.self, from: Data($0.utf8)) }
        try check(raw.count == history.count, "Missing RAW exchange")
        for (i, event) in raw.enumerated() {
            try check(event.exchange_id == i+1 && event.command == history[i].command && event.response == history[i].reply,
                      "Wire and RAW disagree at \(i+1)")
        }
        let csv = try String(contentsOf: csvFile, encoding: .utf8).components(separatedBy: "\r\n").filter { !$0.isEmpty }
        let header = csv[0].components(separatedBy: ",")
        try check(csv.count - 1 == trip.rowCount, "Archive dropped measurements")
        var observed: Set<Int> = []
        var monitorRows = [Int: [String]]()
        var monitorTimes = [Int: Double]()
        for line in csv.dropFirst() {
            let fields = Dictionary(uniqueKeysWithValues: zip(header, line.components(separatedBy: ",")))
            guard let id = fields["exchange_id"].flatMap(Int.init), (1...raw.count).contains(id),
                  let time = fields["elapsed_s"].flatMap(Double.init), let value = fields["value"].flatMap(Double.init),
                  let pid = fields["pid"].flatMap({ Int($0, radix: 16) }),
                  let name = fields["parameter"], let unit = fields["unit"],
                  let channel = DashChannel.from(pid: pid, name: name, unit: unit)
            else { throw Failure("Invalid CSV row: \(line)") }
            let event = raw[id - 1]
            let expected: Double?
            if pid > 255 {
                try check(event.command == String(format: "%04X", pid), "Wrong monitor receipt")
                let cylinder = pid - 0x06A1
                try check(unit == "count", "Wrong Mode 06 unit")
                monitorRows[id, default: []].append(name)
                if let prior = monitorTimes[id] { try check(prior == time, "Split monitor timestamps") }
                monitorTimes[id] = time
                expected = Double(name == "misfires_cycle_cyl_\(cylinder)" ? cycleCount(cylinder) : historicalCount(cylinder))
            } else {
                let wirePIDs = try pidList(event.command)
                try check(event.command.hasPrefix("01") && wirePIDs.contains(pid), "Wrong PID receipt")
                expected = sensors[pid]?.value
            }
            try check(expected == value && fields["timestamp_utc"] == event.received_at && fields["sent_at"] == event.sent_at,
                      "Value or timestamp mismatch for \(pid)")
            let display = trip.dashboard.lastSample(channel, at: time)
            let displayValue = pid == 0x59 ? 50.0 : value
            try check(display?.value == displayValue && display?.time == time, "Archive value or time mismatch for \(pid)")
            observed.insert(channel.id)
        }
        try check(observed.isSuperset(of: Set(sensors.keys).union(0x06A2...0x06A9)) &&
                  observed.count == sensors.count + 16, "Missing V8 channels")
        for cylinder in 1...8 {
            let command = String(format: "%04X", 0x06A1 + cylinder)
            let events = raw.filter { $0.command == command }
            try check(events.count == 1, "Extra monitor request \(command)")
            try check(monitorRows[events[0].exchange_id] == ["misfires_cycle_cyl_\(cylinder)", "misfires_ewma_cyl_\(cylinder)"],
                      "Missing or misordered cylinder pair")
        }
        print("Synthetic V8 \(addresses[0]): \(raw.count) exchanges, \(trip.rowCount) matching CSV/archive readings, \(observed.count) channels")
    }
}
