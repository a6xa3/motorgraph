import Foundation

/// Changes ELM display formatting only after a confirmed stationary start. Every
/// wire exchange goes through the original logger; the decoder receives canonical
/// spaced CAN lines. An ELM response-count digit is local adapter syntax.
@MainActor
final class ELMFastReader {
    private var sawStartingSpeed = false
    private var configure = false
    private var enabled = false
    private var compact = false
    private var allowCounts = true
    private var learned: [String: (lines: Int, successes: Int)] = [:]
    private var candidate: (query: String, lines: Int, hinted: Bool)?

    func didDecode(_ packet: [LiveReading]) {
        if !sawStartingSpeed, let speed = packet.first(where: { $0.pid == 0x0D }) {
            sawStartingSpeed = true
            configure = speed.status == "ok" && speed.value == 0
        }
        guard let previous = candidate else { return }
        candidate = nil
        guard !packet.isEmpty, packet.allSatisfy({ $0.status == "ok" && $0.value != nil }) else {
            if previous.hinted { allowCounts = false }
            learned.removeValue(forKey: previous.query)
            return
        }
        let prior = learned[previous.query]
        let successes = prior?.lines == previous.lines ? min(2, (prior?.successes ?? 0) + 1) : 1
        learned[previous.query] = (previous.lines, successes)
    }

    func ask(_ query: String, exchange: (String) async throws -> String) async throws -> String {
        candidate = nil
        if configure {
            configure = false
            enabled = true
            let reply = try await exchange("ATS0")
            let lines = try Self.body(reply)
            compact = lines == ["OK"]
            if !compact { allowCounts = false }
            if !compact && lines != ["?"] {
                guard try await Self.body(exchange("ATS1")) == ["OK"] else {
                    throw ReaderIssue("Адаптер не подтвердил формат ответа.")
                }
            }
        }
        let profile = learned[query]
        let hint = enabled && allowCounts && profile?.successes == 2 ? profile?.lines : nil
        let wire = hint.map { query + " " + String($0, radix: 16, uppercase: true) } ?? query
        var raw = try await exchange(wire)
        var lines = try Self.body(raw)
        var hinted = hint != nil
        if hinted && lines == ["?"] {
            // A well-framed syntax rejection is the only automatic retry. A
            // timeout, missing prompt or unsolicited response always ends the session.
            allowCounts = false
            hinted = false
            raw = try await exchange(query)
            lines = try Self.body(raw)
        }
        guard enabled, query.hasPrefix("01") || query.hasPrefix("06") else { return raw }
        let canonical = compact ? lines.map(Self.expand) : lines
        // A pending frame is optional and must never increase the learned line count.
        if canonical == ["CAN ERROR"] {
            // No CAN data arrived. Relearn this request without a line hint,
            // leaving independent, validated requests alone.
            learned.removeValue(forKey: query)
        } else if query.hasPrefix("01"), canonical.first?.hasPrefix("7E8 03 7F 01 78") == true {
            learned.removeValue(forKey: query)
            if hinted { allowCounts = false }
        } else if query.hasPrefix("01"), (1...15).contains(canonical.count),
           canonical.allSatisfy({ $0.hasPrefix("7E8 ") }) {
            candidate = (query, canonical.count, hinted)
        } else if hinted {
            allowCounts = false
        }
        return compact ? canonical.joined(separator: "\r") + "\r>" : raw
    }

    private static func body(_ raw: String) throws -> [String] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.last == ">", !text.dropLast().contains(">") else {
            throw ReaderIssue("Нарушена граница ответа ELM. Опрос остановлен.")
        }
        return text.dropLast().split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces).uppercased()
        }.filter { !$0.isEmpty }
    }

    private static func expand(_ line: String) -> String {
        let data = Array(line.utf8)
        guard (7...19).contains(data.count), data.count % 2 == 1, line.hasPrefix("7E8"),
              data.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) else { return line }
        var result = "7E8"
        for i in stride(from: 3, to: data.count, by: 2) {
            result += " " + String(decoding: data[i...i + 1], as: UTF8.self)
        }
        return result
    }

    private struct ReaderIssue: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
