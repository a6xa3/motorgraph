import Darwin
import Foundation

enum AFMMode: String, CaseIterable, Sendable {
    case v4 = "V4"
    case v8 = "V8"
    case unknown
}

enum AFMSource: String, Sendable {
    case cluster = "cluster_manual"
    case ecu
    case simulation
}

struct AFMEvent: Equatable, Sendable {
    let time: Double
    let utc: String
    let mode: AFMMode
    let source: AFMSource
}

/// Point observations. Repeated readings and loss of visibility are both meaningful.
struct AFMTimeline: Sendable {
    private(set) var events: [AFMEvent] = []

    init() {}

    mutating func append(_ event: AFMEvent) {
        guard event.time.isFinite, event.time >= 0 else { return }
        if let latest = events.last, event.time < latest.time {
            // Imported observations can precede points already present in the archive.
            events.insert(event, at: endIndex(at: event.time))
        } else {
            events.append(event)
        }
    }

    /// Last observation at or before the cursor, including explicit unknown states.
    func last(at time: Double) -> AFMEvent? {
        guard time.isFinite else { return nil }
        let index = endIndex(at: time)
        return index > 0 ? events[index - 1] : nil
    }

    private func endIndex(at time: Double) -> Int {
        var low = 0, high = events.count
        while low < high {
            let middle = low + (high - low) / 2
            if events[middle].time <= time { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

final class AFMJournal {
    private static let header = "timestamp_utc,elapsed_s,mode,source"
    private let simulated: Bool
    private var file: FileHandle?
    private var clock = CSVPacketClock()

    init(folder: URL, simulated: Bool) throws {
        if let declared = try Self.simulation(in: folder), declared != simulated { throw JournalError.invalidEvent }
        self.simulated = simulated
        let url = folder.appendingPathComponent("afm.csv")
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data((Self.header + "\r\n").utf8))
            file = handle
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func append(_ event: AFMEvent) throws {
        guard let file else { throw CocoaError(.fileWriteUnknown) }
        guard Self.valid(event, simulated: simulated, clock: &clock) else { throw JournalError.invalidEvent }
        let row = [event.utc, String(event.time), event.mode.rawValue, event.source.rawValue].joined(separator: ",")
        let offset = try file.offset()
        do {
            try file.write(contentsOf: Data((row + "\r\n").utf8))
        } catch {
            try? file.truncate(atOffset: offset)
            close()
            throw error
        }
    }

    func close() {
        try? file?.close()
        file = nil
    }

    static func load(folder: URL) throws -> AFMTimeline {
        let data: Data
        do {
            data = try Data(contentsOf: folder.appendingPathComponent("afm.csv"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AFMTimeline()
        }
        var simulated = try simulation(in: folder)
        // A live reader can catch a write in progress. Only the terminating LF commits a row.
        guard let end = data.lastIndex(of: 10) else { throw JournalError.invalidHeader }
        let lines = data[..<end].split(separator: 10, omittingEmptySubsequences: false)
        func text(_ line: Data.SubSequence) -> String? {
            String(data: line.last == 13 ? line.dropLast() : line, encoding: .utf8)
        }
        guard let first = lines.first, text(first) == header else { throw JournalError.invalidHeader }
        var result = AFMTimeline(), clock = CSVPacketClock()
        for (index, line) in lines.dropFirst().enumerated() {
            let fields = text(line)?.split(separator: ",", omittingEmptySubsequences: false) ?? []
            guard fields.count == 4, let time = Double(fields[1]),
                  let mode = AFMMode(rawValue: String(fields[2])), let source = AFMSource(rawValue: String(fields[3])) else {
                throw JournalError.invalidRow(index + 2)
            }
            let event = AFMEvent(time: time, utc: String(fields[0]), mode: mode, source: source)
            let expected = simulated ?? (source == .simulation)
            guard valid(event, simulated: expected, clock: &clock) else { throw JournalError.invalidRow(index + 2) }
            simulated = expected
            result.append(event)
        }
        return result
    }

    private struct Metadata: Decodable { let simulation: Bool? }

    private static func simulation(in folder: URL) throws -> Bool? {
        do {
            let contents = try Data(contentsOf: folder.appendingPathComponent("meta.json"))
            if let declared = try JSONDecoder().decode(Metadata.self, from: contents).simulation { return declared }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {}
        return folder.lastPathComponent.hasPrefix("SIM_") ? true : nil
    }

    private static func valid(_ event: AFMEvent, simulated: Bool, clock: inout CSVPacketClock) -> Bool {
        guard event.source == (simulated ? AFMSource.simulation : .cluster), event.time.isFinite,
              event.time >= 0, event.time <= Double(Int.max / 1000),
              event.utc.utf8.count == 27, event.utc.hasSuffix("Z"),
              let stamp = clock.parse(event.utc), stamp.digits == 6 else { return false }
        return HostInstant(unixMicroseconds: stamp.microseconds, monotonicNanoseconds: 0).utc == event.utc
    }

    private enum JournalError: LocalizedError {
        case invalidHeader, invalidEvent, invalidRow(Int)
        var errorDescription: String? {
            switch self {
            case .invalidHeader: return "Повреждён заголовок afm.csv."
            case .invalidEvent: return "У отметки AFM неверное время или источник."
            case let .invalidRow(number): return "Не удалось прочитать строку \(number) в afm.csv."
            }
        }
    }
}
