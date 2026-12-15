import Foundation

/// One Mode 06 request per background slot. A cylinder can return both
/// the current cycle and the historical moving average in one reply.
struct LiveMisfires {
    private enum Test: UInt8, CaseIterable {
        case cycle = 0x0C
        case ewma = 0x0B
    }

    private var page: Int? = 0
    private var monitors: [Int] = []
    private var index = 0
    private var knownTests: [Int: Set<Test>] = [:]

    var nextCommand: String? {
        if let page { return String(format: "06%02X", page) }
        guard monitors.indices.contains(index) else { return nil }
        return String(format: "06%02X", monitors[index])
    }

    mutating func consume(_ payload: [UInt8]?, failure: String = "invalid_mode06") -> [LiveReading] {
        if let base = page {
            page = nil
            guard let payload, payload.count == 6, payload[0] == 0x46, payload[1] == UInt8(base) else { return [] }
            let mask = payload.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            if base == 0xA0 {
                monitors = (0xA2...0xA9).filter { mask & (UInt32(1) << (32 - ($0 - base))) != 0 }
            } else if mask & 1 != 0 {
                page = base + 0x20
            }
            return []
        }
        guard monitors.indices.contains(index) else { return [] }
        let mid = monitors[index]
        index = (index + 1) % monitors.count
        let values = Self.counts(payload, mid: UInt8(mid))
        // Never introduce an EWMA channel on a failed or cycle-only reply.
        // Once observed, keep both error rows linked to the same exchange.
        if !values.isEmpty { knownTests[mid, default: []].formUnion(values.keys) }
        let expected = knownTests[mid] ?? [.cycle]
        return Test.allCases.filter { expected.contains($0) }.map { test in
            let name = test == .cycle ? "misfires_cycle_cyl_" : "misfires_ewma_cyl_"
            let value = values[test]
            return LiveReading(pid: 0x0600 | mid, name: name + String(mid - 0xA1),
                               unit: "count", value: value, status: value == nil ? failure : "ok")
        }
    }

    private static func counts(_ bytes: [UInt8]?, mid: UInt8) -> [Test: Double] {
        guard let bytes, bytes.first == 0x46, bytes.count > 1, (bytes.count - 1).isMultiple(of: 9) else { return [:] }
        var found: [Test: Double] = [:]
        var seen: Set<Test> = []
        for i in stride(from: 1, to: bytes.count, by: 9) {
            guard bytes[i] == mid else { return [:] }
            guard let test = Test(rawValue: bytes[i + 1]) else { continue }
            guard seen.insert(test).inserted, bytes[i + 2] == 0x24 else {
                // Reject the ambiguous test without losing a valid sibling.
                found.removeValue(forKey: test)
                continue
            }
            found[test] = Double(Int(bytes[i + 3]) * 256 + Int(bytes[i + 4]))
        }
        return found
    }
}

