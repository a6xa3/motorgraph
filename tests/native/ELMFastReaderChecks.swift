import Foundation

@main
enum ELMFastReaderChecks {
    private enum CheckError: Error { case timeout, unexpected }
    @MainActor static func main() async throws {
        let raw = "7E81012410C0BB83480\r7E821407FFF10012C44\r7E82280002301900000\r\r>"
        let plain = "7E8 10 12 41 0C 0B B8 34 80\r7E8 21 40 7F FF 10 01 2C 44\r7E8 22 80 00 23 01 90 00 00\r>"
        let group = "010C34104423"
        let speed = LiveReading(pid: 0x0D, name: "speed", unit: "km/h", value: 0, status: "ok")
        let reading = LiveReading(pid: 0x0C, name: "rpm", unit: "rpm", value: 750, status: "ok")
        let fast = ELMFastReader()
        fast.didDecode([speed])
        var wire: [String] = []
        var reject = false
        func exchange(_ command: String) async throws -> String {
            wire.append(command)
            switch command {
            case "ATS0": return "OK\r\r>"
            case group: return raw
            case group + " 3": return reject ? "?\r>" : raw
            default: throw CheckError.unexpected
            }
        }
        for _ in 0..<3 {
            let result = try await fast.ask(group, exchange: exchange)
            precondition(result == plain)
            fast.didDecode([reading])
        }
        precondition(wire == ["ATS0", group, group, group + " 3"])
        reject = true
        let recovered = try await fast.ask(group, exchange: exchange)
        precondition(recovered == plain && wire.suffix(2) == [group + " 3", group])
        fast.didDecode([reading])
        _ = try await fast.ask(group, exchange: exchange)
        precondition(wire.last == group)
        // Broken prompt and timeout end the exchange. Never retry on ambiguity.
        var attempts = 0
        do {
            _ = try await fast.ask(group) { _ in attempts += 1; return raw + ">" }
            fatalError("Multiple prompts accepted")
        } catch { precondition(attempts == 1) }
        do {
            _ = try await fast.ask(group) { _ in attempts += 1; throw CheckError.timeout }
            fatalError("Timeout swallowed")
        } catch CheckError.timeout { precondition(attempts == 2) }
        let otherECU = try await fast.ask("010D") { _ in "7E903410D00\r>" }
        precondition(otherECU.contains("7E903410D00") && !otherECU.contains("7E8 "))
        let delayed = ELMFastReader()
        delayed.didDecode([speed])
        for _ in 0..<3 {
            _ = try await delayed.ask("010C") { command in
                if command == "ATS0" { return "OK\r>" }
                precondition(command == "010C", "A pending frame was counted as a permanent response line")
                return "7E8037F0178\r7E804410C0BB8\r>"
            }
            delayed.didDecode([reading])
        }
        let transient = ELMFastReader()
        transient.didDecode([speed])
        for _ in 0..<2 {
            for command in ["010D", "010C"] {
                _ = try await transient.ask(command) { wire in
                    if wire == "ATS0" { return "OK\r>" }
                    precondition(wire == command)
                    return wire == "010D" ? "7E803410D00\r>" : "7E804410C0BB8\r>"
                }
                transient.didDecode(command == "010D" ? [speed] : [reading])
            }
        }
        var sends = 0
        let fault = try await transient.ask("010C") { wire in
            sends += 1
            precondition(wire == "010C 1")
            return "CAN ERROR\r\r>"
        }
        precondition(fault == "CAN ERROR\r>" && sends == 1)
        transient.didDecode([LiveReading(pid: 0x0C, name: "rpm", unit: "rpm", value: nil, status: "CAN ERROR")])
        _ = try await transient.ask("010D") { wire in
            precondition(wire == "010D 1", "An unrelated query lost its validated hint")
            return "7E803410D00\r>"
        }
        transient.didDecode([speed])
        for expected in ["010C", "010C", "010C 1"] {
            _ = try await transient.ask("010C") { wire in
                precondition(wire == expected)
                return "7E804410C0BB8\r>"
            }
            transient.didDecode([reading])
        }
        let legacy = ELMFastReader()
        legacy.didDecode([speed])
        for _ in 0..<4 {
            _ = try await legacy.ask(group) { command in
                if command == "ATS0" { return "?\r>" }
                precondition(command == group, "Do not send count hints if compact mode is unsupported")
                return plain
            }
            legacy.didDecode([reading])
        }
        let moving = ELMFastReader()
        moving.didDecode([LiveReading(pid: 0x0D, name: "speed", unit: "km/h", value: 35, status: "ok")])
        for _ in 0..<3 {
            _ = try await moving.ask(group) { precondition($0 == group); return plain }
            moving.didDecode([reading])
        }
        print("Receiver checks passed")
    }
}
