import Darwin
import Foundation

struct HostInstant: Sendable, Equatable {
    let unixMicroseconds: Int64
    let monotonicNanoseconds: UInt64

    static func now() -> Self {
        let ticks = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        var wall = timespec()
        clock_gettime(CLOCK_REALTIME, &wall)
        return Self(unixMicroseconds: Int64(wall.tv_sec) * 1_000_000 + Int64(wall.tv_nsec) / 1_000,
                    monotonicNanoseconds: ticks)
    }

    var utc: String {
        var seconds = time_t(unixMicroseconds / 1_000_000)
        var fraction = unixMicroseconds % 1_000_000
        if fraction < 0 {
            seconds -= 1
            fraction += 1_000_000
        }
        var date = tm()
        gmtime_r(&seconds, &date)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%06dZ",
                      date.tm_year + 1900, date.tm_mon + 1, date.tm_mday,
                      date.tm_hour, date.tm_min, date.tm_sec, Int32(fraction))
    }

    func seconds(since earlier: Self) -> Double {
        // Subtract at full precision before converting a short interval to seconds.
        // Signed modular subtraction also handles the counter crossing UInt64.max.
        Double(Int64(bitPattern: monotonicNanoseconds &- earlier.monotonicNanoseconds)) / 1_000_000_000
    }
}

struct OBDExchangeTime: Sendable {
    let sent: HostInstant
    let firstByte: HostInstant?
    let received: HostInstant?
    let finished: HostInstant
}

/// The BLE notification and the write acknowledgement can arrive in either order.
struct ELMReply {
    let sent: HostInstant
    private(set) var bytes = Data()
    private var firstByte: HostInstant?
    private var received: HostInstant?
    private var acknowledged = false

    init(sent: HostInstant) { self.sent = sent }

    mutating func append(_ fragment: Data, at time: HostInstant) throws {
        guard !fragment.isEmpty else { return }
        if firstByte == nil { firstByte = time }
        bytes.append(fragment)
        guard bytes.count <= 65_536,
              fragment.allSatisfy({ [9, 10, 13].contains($0) || (0x20...0x7E).contains($0) }) else {
            received = nil
            throw FrameError.invalidASCII
        }
        if let prompt = fragment.firstIndex(of: 0x3E) {
            guard received == nil, fragment.suffix(from: prompt + 1).allSatisfy(Self.isWhitespace) else {
                received = nil
                throw FrameError.invalidPrompt
            }
            received = time
        } else if received != nil, !fragment.allSatisfy(Self.isWhitespace) {
            received = nil
            throw FrameError.invalidPrompt
        }
    }

    mutating func acknowledge() { acknowledged = true }

    var response: String? {
        guard acknowledged, received != nil else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    func timing(finished: HostInstant) -> OBDExchangeTime {
        OBDExchangeTime(sent: sent, firstByte: firstByte, received: received, finished: finished)
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool { [9, 10, 13, 32].contains(byte) }

    private enum FrameError: LocalizedError {
        case invalidASCII, invalidPrompt
        var errorDescription: String? {
            switch self {
            case .invalidASCII: return "Повреждённый ASCII-ответ сканера."
            case .invalidPrompt: return "Повреждённая граница ответа ELM."
            }
        }
    }
}
