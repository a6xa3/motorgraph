import Foundation

@main
@MainActor
enum LiveMisfiresChecks {
    static func discover(_ high: UInt8, _ low: UInt8) -> LiveMisfires {
        var source = LiveMisfires()
        for page in stride(from: 0, to: 0xA0, by: 32) {
            precondition(source.nextCommand == String(format: "06%02X", page))
            precondition(source.consume([0x46, UInt8(page), 0, 0, 0, 1]).isEmpty)
        }
        precondition(source.consume([0x46, 0xA0, high, low, 0, 0]).isEmpty)
        return source
    }

    static func main() {
        // A sparse bitmap with cylinders 1, 3 and 8. MID AA lies outside the supported eight.
        var source = discover(0x50, 0xC0)
        precondition(source.nextCommand == "06A2")
        let history: [UInt8] = [0xA2, 0x0B, 0x24, 1, 8, 0, 0, 255, 255]
        let cycle: [UInt8] = [0xA2, 0x0C, 0x24, 0, 0, 0, 0, 255, 255]
        let response = [0x46] + history + cycle
        let pair = source.consume(response)
        precondition(pair.map(\.name) == ["misfires_cycle_cyl_1", "misfires_ewma_cyl_1"])
        precondition(pair.map(\.value) == [0, 264])
        precondition(pair.allSatisfy { $0.pid == 0x06A2 && $0.unit == "count" && $0.status == "ok" })
        precondition(source.nextCommand == "06A4")
        let wrong = source.consume(response)
        precondition(wrong.count == 1 && wrong[0].pid == 0x06A4)
        precondition(wrong[0].value == nil && wrong[0].status == "invalid_mode06")
        precondition(source.nextCommand == "06A9")
        let eighth = source.consume([0x46, 0xA9, 0x0C, 0x24, 0xFF, 0xFF, 0, 0, 255, 255])
        precondition(eighth.count == 1 && eighth[0].pid == 0x06A9 && eighth[0].value == 65535)
        precondition(source.nextCommand == "06A2")
        let failed = source.consume(nil, failure: "CAN ERROR")
        precondition(failed.map(\.name) == pair.map(\.name))
        precondition(failed.allSatisfy { $0.value == nil && $0.status == "CAN ERROR" })

        var single = discover(0x40, 0)
        let historyOnly = single.consume([0x46] + history)
        precondition(historyOnly.count == 1 && historyOnly[0].name == "misfires_ewma_cyl_1")
        precondition(single.consume([0x46] + cycle + history).map(\.value) == [0, 264])
        precondition(single.consume(response + cycle).map(\.value) == [nil, 264])
        precondition(single.consume(response + history).map(\.value) == [0, nil])
        var invalid = response
        invalid[3] = 0x23
        precondition(single.consume(invalid).map(\.value) == [0, nil])
        invalid[12] = 0x23
        precondition(single.consume(invalid).map(\.value) == [nil, nil])
        invalid = response
        invalid[10] = 0xA3
        for bytes in [invalid, Array(response.dropLast()), [0x41] + history + cycle] {
            let rows = single.consume(bytes)
            precondition(rows.count == 2 && rows.allSatisfy { $0.value == nil && $0.status == "invalid_mode06" })
        }
        let otherECU = try? LiveOBD.payload(["7E9 10 0A 46 A2 0B 24 01 08", "7E9 21 00 00 FF FF"])
        precondition(otherECU == nil)
        precondition(single.consume(otherECU).map(\.value) == [nil, nil])
        precondition(single.consume(response).map(\.value) == [0, 264])

        var unavailable = LiveMisfires()
        precondition(unavailable.consume(nil).isEmpty)
        precondition(unavailable.nextCommand == nil)
        precondition(unavailable.consume(response).isEmpty)
        var empty = discover(0, 0)
        precondition(empty.nextCommand == nil && empty.consume(response).isEmpty)
        print("Live misfire checks passed")
    }
}
