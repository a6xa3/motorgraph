import Foundation
import SQLite3

enum OilEvent: String, CaseIterable {
    case start, note, check

    var title: String {
        switch self {
        case .start: return "Начало серии / после замены"
        case .note: return "Проверка / доливка"
        case .check: return "Возврат к исходной отметке"
        }
    }
}

enum OilLevel: String, CaseIterable {
    case unknown = "Уровень не измерен"
    case belowMinimum = "Ниже MIN"
    case minimum = "MIN"
    case between = "Между MIN и MAX"
    case maximum = "MAX"
    case aboveMaximum = "Выше MAX"

    var isReference: Bool { self == .between || self == .maximum }
}

struct OilEntry: Identifiable {
    let id: Int64
    let km: Int
    let ml: Int
    let event: OilEvent
    let level: OilLevel
    let recordedUTC: String?
}

struct OilInterval: Equatable {
    let distanceKM: Int
    let addedML: Int
    var litresPer1000KM: Double { Double(addedML) / Double(distanceKM) }
}

struct OilSummary {
    private(set) var reading: OilEntry?
    private(set) var intervals: [OilInterval] = []

    init(_ entries: [OilEntry]) {
        var anchor: Int?
        var added = 0
        for entry in entries {
            if entry.level != .unknown { reading = entry }
            if entry.event == .start {
                anchor = entry.km
                added = 0
                intervals.removeAll()
                continue
            }
            added += entry.ml
            if entry.event == .check, let previous = anchor, entry.km > previous {
                intervals.append(OilInterval(distanceKM: entry.km - previous, addedML: added))
                anchor = entry.km
                added = 0
            }
        }
    }
}

private struct OilJournalError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// One SQLite file per vehicle and data source. The Audi names are the original journal paths.
struct OilJournal {
    let file: URL

    init?(root: URL, vehicle: TripVehicle, simulated: Bool) {
        let name: String
        switch vehicle {
        case .unspecified: return nil
        case .audiQ3: name = "oil.sqlite3"
        case .escalade: name = "oil-escalade.sqlite3"
        }
        file = root.appendingPathComponent((simulated ? "SIM_" : "") + name)
    }

    func history() throws -> [OilEntry] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let db = try OilDatabase(file: file, writable: false)
        // SQLite can leave an empty file after a first transaction rolls back.
        let exists = try db.statement("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='oil'") { row in
            try db.expect(sqlite3_step(row), SQLITE_ROW)
            return sqlite3_column_int(row, 0) > 0
        }
        return exists ? try db.entries() : []
    }

    func save(odometer: String, added: String, event: OilEvent, level: OilLevel) throws -> [OilEntry] {
        func number(_ input: String, maximum: Int) -> Int? {
            let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
                  let n = Int(text), n <= maximum else { return nil }
            return n
        }
        guard let km = number(odometer, maximum: 9_999_999) else {
            throw OilJournalError("Укажите показание одометра в целых километрах.")
        }
        guard let ml = number(added, maximum: 99_999) else {
            throw OilJournalError("Введите доливку в целых миллилитрах, включая ноль.")
        }
        if event != .note && !level.isReference {
            throw OilJournalError("Для сравнения нужна контрольная отметка в рабочем диапазоне.")
        }
        if event == .start && ml != 0 {
            throw OilJournalError("Старт фиксирует уровень после обслуживания. Введите ноль в поле доливки.")
        }
        if event == .note && level == .unknown && ml == 0 {
            throw OilJournalError("Укажите измеренный уровень или объём доливки.")
        }

        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try OilDatabase(file: file, writable: true)
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.execute("""
                CREATE TABLE IF NOT EXISTS oil (id INTEGER PRIMARY KEY, km INTEGER, ml INTEGER,
                    kind TEXT, level TEXT, recorded_utc TEXT DEFAULT CURRENT_TIMESTAMP)
                """)
            var rows = try db.entries()
            if let last = rows.last, km < last.km {
                throw OilJournalError("Пробег меньше предыдущей записи.")
            }
            if event == .check {
                guard let anchor = rows.last(where: { $0.event == .start || $0.event == .check }),
                      km > anchor.km, level == anchor.level else {
                    throw OilJournalError("Нужны исходная запись, больший пробег и та же точная отметка.")
                }
            }
            try db.statement("INSERT INTO oil(km, ml, kind, level) VALUES(?, ?, ?, ?)") { row in
                try db.expect(sqlite3_bind_int64(row, 1, Int64(km)), SQLITE_OK)
                try db.expect(sqlite3_bind_int64(row, 2, Int64(ml)), SQLITE_OK)
                // SQLite copies each string before Swift releases its temporary C buffer.
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                try db.expect(sqlite3_bind_text(row, 3, event.rawValue, -1, transient), SQLITE_OK)
                try db.expect(sqlite3_bind_text(row, 4, level.rawValue, -1, transient), SQLITE_OK)
                try db.expect(sqlite3_step(row), SQLITE_DONE)
            }
            rows += try db.entries(newestOnly: true)
            try db.execute("COMMIT")
            return rows
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }
}

private final class OilDatabase {
    private let handle: OpaquePointer

    init(file: URL, writable: Bool) throws {
        var db: OpaquePointer?
        let flags = writable ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READONLY
        let status = sqlite3_open_v2(file.path, &db, flags, nil)
        guard status == SQLITE_OK, let db else {
            let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite \(status)"
            sqlite3_close(db)
            throw OilJournalError("Не удалось открыть журнал масла. \(detail)")
        }
        handle = db
        sqlite3_busy_timeout(db, 3_000)
    }

    deinit { sqlite3_close(handle) }

    func expect(_ result: Int32, _ expected: Int32) throws {
        guard result == expected else {
            throw OilJournalError("Журнал масла недоступен. \(String(cString: sqlite3_errmsg(handle)))")
        }
    }

    func execute(_ sql: String) throws {
        try expect(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
    }

    func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        try expect(sqlite3_prepare_v2(handle, sql, -1, &stmt, nil), SQLITE_OK)
        guard let stmt else { throw OilJournalError("Пустой запрос журнала масла.") }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    func entries(newestOnly: Bool = false) throws -> [OilEntry] {
        let sql = "SELECT id, km, ml, kind, level, recorded_utc FROM oil ORDER BY id"
        return try statement(sql + (newestOnly ? " DESC LIMIT 1" : "")) { stmt in
            var entries = [OilEntry]()
            var status = sqlite3_step(stmt)
            while status == SQLITE_ROW {
                guard sqlite3_column_type(stmt, 1) == SQLITE_INTEGER, sqlite3_column_type(stmt, 2) == SQLITE_INTEGER,
                      let kind = sqlite3_column_text(stmt, 3), let level = sqlite3_column_text(stmt, 4),
                      let event = OilEvent(rawValue: String(cString: kind)),
                      let mark = OilLevel(rawValue: String(cString: level)) else {
                    throw OilJournalError("В журнале масла есть запись с неизвестным форматом.")
                }
                let km = Int(sqlite3_column_int64(stmt, 1)), ml = Int(sqlite3_column_int64(stmt, 2))
                guard (0...9_999_999).contains(km), (0...99_999).contains(ml) else {
                    throw OilJournalError("В журнале масла есть показание за пределами допустимого диапазона.")
                }
                entries.append(OilEntry(id: sqlite3_column_int64(stmt, 0), km: km, ml: ml,
                                        event: event, level: mark, recordedUTC: sqlite3_column_text(stmt, 5).map { String(cString: $0) }))
                status = sqlite3_step(stmt)
            }
            try expect(status, SQLITE_DONE)
            return entries
        }
    }
}
