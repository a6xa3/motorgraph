import Foundation

@MainActor
private final class FakeSerialPort: ClassicPort {
    var onEvent: ((ClassicEvent) -> Void)?
    var address: String?
    var writes: [String] = []
    var closeCount = 0
    var finishOpening = true
    var answer: ((Int) -> Void)?

    func open(address: String) {
        self.address = address
        if finishOpening { onEvent?(.opened("OBD-II")) }
    }

    func write(_ data: Data, token: Int) {
        writes.append(String(decoding: data, as: UTF8.self))
        answer?(token)
    }

    func send(_ text: String) { onEvent?(.data(Data(text.utf8), .now())) }
    func close() { closeCount += 1 }
}

@main
struct ClassicTransportChecks {
    @MainActor static func main() async throws {
        let address = "02:1A:2B:3C:4D:5E"
        let alias = "02-1a-2b-3c-4d-5e"
        precondition(ClassicTransport.canonicalAddress(alias) == address)
        for invalid in ["/dev/cu.test", "00:00:00:00:00:00", "FF:FF:FF:FF:FF:FF", "02:1A-2B:3C:4D:5E",
                        "A:2B:3C:4D:5E:6F", "02:1A:2B:3C:4D:5X", "02:1A:2B:3C:4D:5E:"] {
            precondition(ClassicTransport.canonicalAddress(invalid) == nil)
        }
        func candidate(paired: Bool = true, major: UInt32 = 31, services: UInt32 = 0, ports: [UInt8] = [7]) -> ClassicScanner? {
            ClassicScanner(address: alias, name: " \nOBD-II\r", paired: paired, major: major, services: services, serialPorts: ports)
        }
        precondition(candidate()?.name == "OBD-II" && candidate()?.address == address && candidate()?.channel == 7)
        precondition(candidate(paired: false) == nil && candidate(major: 4) == nil && candidate(major: 2) == nil)
        precondition(candidate(services: 0x100) == nil && candidate(services: 0x200) == nil)
        for ports: [UInt8] in [[], [0], [31], [1, 2], [4, 4]] { precondition(candidate(ports: ports) == nil) }

        let port = FakeSerialPort()
        let link = ClassicTransport(address: alias, port: port, replyTimeout: .seconds(1))
        try await link.connect()
        precondition(port.address == address && port.writes.isEmpty)
        precondition(link.scannerInfo?.service == "1101" && link.scannerInfo?.transport == "bluetooth_spp")
        let otherPort = FakeSerialPort()
        let second = ClassicTransport(address: address, port: otherPort, replyTimeout: .milliseconds(50))
        do { try await second.connect(); preconditionFailure("Second process lock was bypassed") }
        catch { precondition(otherPort.address == nil) }
        do { _ = try await link.ask("ATI\rATI"); preconditionFailure("More than one command") }
        catch { precondition(port.writes.isEmpty) }
        var records: [(String, String, String?)] = []
        link.onExchange = { command, reply, error, timing in
            precondition(timing.firstByte != nil && timing.received != nil)
            records.append((command, reply, error))
        }
        port.answer = { [unowned port] token in
            if token == 1 {
                port.send("ELM327 ")
                port.send("v1.5\r>")
                port.onEvent?(.written(token))
            } else {
                port.onEvent?(.written(token))
                port.send("OK\r>")
            }
        }
        let version = try await link.ask("ATI")
        let echo = try await link.ask("ATE0")
        precondition(version == "ELM327 v1.5\r>" && echo == "OK\r>")
        precondition(records.count == 2 && records[0].1 == version && records[1].2 == nil)
        precondition(port.writes == ["ATI\r", "ATE0\r"])
        port.send("unexpected")
        do { _ = try await link.ask("ATI"); preconditionFailure("Unsolicited data ignored") }
        catch { precondition(port.closeCount == 1 && port.writes.count == 2) }
        link.close()
        precondition(port.closeCount == 1)

        try await second.connect()
        precondition(second.deviceIdentifier == link.deviceIdentifier && link.deviceIdentifier != nil)
        second.onExchange = { command, raw, error, timing in
            precondition(timing.firstByte != nil && timing.received == nil)
            records.append((command, raw, error))
        }
        otherPort.answer = { [unowned otherPort] token in
            otherPort.onEvent?(.written(token))
            otherPort.send("ELM")
        }
        do { _ = try await second.ask("ATI"); preconditionFailure("Missing prompt ignored") }
        catch { precondition(error.localizedDescription.contains("Таймаут")) }
        otherPort.send("327 v1.5\r>")
        do { _ = try await second.ask("ATI"); preconditionFailure("Reused after timeout") }
        catch { precondition(otherPort.writes.count == 1 && otherPort.closeCount == 1) }
        precondition(records.count == 3 && records[2].1 == "ELM" && records[2].2 != nil)

        let opening = FakeSerialPort()
        opening.finishOpening = false
        let stopped = ClassicTransport(address: address, port: opening, replyTimeout: .seconds(1))
        let task = Task { try await stopped.connect() }
        while opening.address == nil { await Task.yield() }
        task.cancel()
        do { try await task.value; preconditionFailure("Open was not cancelled") }
        catch is CancellationError { precondition(opening.closeCount == 1 && opening.writes.isEmpty) }
        print("Bluetooth Classic SPP eligibility, identity, stream framing, partial RAW, timeout and cancellation passed.")
    }
}
