import Foundation

@main
enum ExchangeTimeChecks {
    static func main() throws {
        func stamp(_ us: Int64, _ ns: UInt64 = 0) -> HostInstant {
            HostInstant(unixMicroseconds: us, monotonicNanoseconds: ns)
        }
        precondition(stamp(-1).utc == "1969-12-31T23:59:59.999999Z")
        precondition(stamp(0).utc == "1970-01-01T00:00:00.000000Z")
        precondition(stamp(1_000_001).utc == "1970-01-01T00:00:01.000001Z")
        precondition(stamp(951_782_400_123_456).utc == "2000-02-29T00:00:00.123456Z")

        let before = stamp(1_000_100, UInt64.max - 7)
        let after = stamp(1_000_000, 4)
        precondition(after.utc < before.utc)
        precondition(after.seconds(since: before) == 12e-9 && before.seconds(since: after) == -12e-9)
        precondition(stamp(0, UInt64.max).seconds(since: stamp(0, UInt64.max - 1)) == 1e-9)
        let wall = HostInstant.now()
        precondition(wall.utc.utf8.count == 27 && HostInstant.now().seconds(since: wall) >= 0)

        let sent = stamp(100, 100_000), first = stamp(120, 120_000), prompt = stamp(250, 250_000)
        let trailing = stamp(255, 255_000), ack = stamp(300, 300_000), timeout = stamp(5_000_100, 5_000_100_000)
        var earlyPrompt = ELMReply(sent: sent)
        try earlyPrompt.append(Data(), at: sent)
        try earlyPrompt.append(Data("7E804410C".utf8), at: first)
        try earlyPrompt.append(Data("1234\r>".utf8), at: prompt)
        try earlyPrompt.append(Data("\r\n".utf8), at: trailing)
        precondition(earlyPrompt.response == nil)
        // A failed or missing write ACK must still log the completed notification at its original time.
        let failedACK = earlyPrompt.timing(finished: timeout)
        precondition(failedACK.firstByte == first && failedACK.received == prompt && failedACK.finished == timeout)
        earlyPrompt.acknowledge()
        let success = earlyPrompt.timing(finished: ack)
        precondition(earlyPrompt.response == "7E804410C1234\r>\r\n")
        precondition(success.sent == sent && success.firstByte == first && success.received == prompt && success.finished == ack)

        var earlyACK = ELMReply(sent: sent)
        earlyACK.acknowledge()
        precondition(earlyACK.response == nil)
        try earlyACK.append(Data("OK\r>".utf8), at: prompt)
        let singleFragment = earlyACK.timing(finished: prompt)
        precondition(earlyACK.response == "OK\r>" && singleFragment.firstByte == prompt && singleFragment.received == prompt)

        var partial = ELMReply(sent: sent)
        let noData = partial.timing(finished: timeout)
        precondition(noData.sent == sent && noData.firstByte == nil && noData.received == nil)
        try partial.append(Data("7E8".utf8), at: first)
        partial.acknowledge()
        let timedOut = partial.timing(finished: timeout)
        precondition(partial.response == nil && timedOut.firstByte == first && timedOut.received == nil
                     && timedOut.finished == timeout && partial.bytes == Data("7E8".utf8))

        for bytes in [Data("OK>BAD".utf8), Data(">>".utf8), Data([0xFF, 0x3E])] {
            var invalid = ELMReply(sent: sent)
            do {
                try invalid.append(bytes, at: first)
                preconditionFailure("Malformed frames must fail")
            } catch {
                let timing = invalid.timing(finished: first)
                precondition(timing.firstByte == first && timing.received == nil && invalid.bytes == bytes)
            }
        }
        for trailer in [Data("BAD".utf8), Data(">".utf8), Data([0xFF])] {
            var invalid = ELMReply(sent: sent)
            try invalid.append(Data("OK>".utf8), at: prompt)
            do {
                try invalid.append(trailer, at: trailing)
                preconditionFailure("Unexpected data after a prompt must invalidate the exchange")
            } catch {
                invalid.acknowledge()
                precondition(invalid.response == nil && invalid.timing(finished: trailing).received == nil)
            }
        }
        print("Exchange timestamps, UTC, counter wrap, framing, ACK ordering and timeouts passed")
    }
}
