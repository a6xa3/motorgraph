import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

@main
enum TripDataChecks {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("measurements.csv")
        let header = "timestamp_utc,elapsed_s,pid,parameter,value,unit,status"
        func load(_ lines: [String]) throws -> TripData {
            try lines.joined(separator: "\r\n").write(to: url, atomically: true, encoding: .utf8)
            return try TripData.load(url)
        }
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw CheckFailure(message) }
        }

        let saved = try load([
            "\u{FEFF}" + header + ",power_estimate_ps,power_status",
            "one,0.125,0C,\"rpm, \"\"engine\"\"\",2800,rpm,ok,98.4,ok",
            "one,0.125,23,rail,12340,kPa,ok,,",
            "one,0.125,24,oxygen,1.1,ratio,ok,,",
            "one,0.125,34,oxygen,0.99,ratio,ok,,",
            "one,0.125,44,commanded,0.8,ratio,ok,,",
            "two,1.375,0C,\"rpm\nmultiline\",,rpm,no_data,80,idle",
            "three,1.5,23,rail,NaN,kPa,ok,,",
            "incomplete,2,23"
        ])
        try check(saved.rowCount == 7 && saved.duration == 1.5 && !saved.reconstructedPower,
                  "Пакеты нового CSV или его неполная последняя строка")
        try check(saved.quality.invalidReadings == 2 && saved.quality.affectedPackets == 2
                  && saved.quality.skippedRows == 1, "Не разделены ошибки измерений и импорта CSV")
        let errors = try load([
            header + ",exchange_id",
            "a,0,0C,rpm,,rpm,NO DATA,1",
            "a,0,34,lambda,,ratio,NO DATA,1",
            "a,0,0D,speed,0,km/h,ok,2",
            "a,0,10,maf,,g/s,timeout,3"
        ])
        try check(errors.quality.invalidReadings == 3 && errors.quality.affectedPackets == 2
                  && errors.quality.worstTenSeconds?.packets == 2 && errors.quality.canErrorPackets == 0
                  && errors.quality.lastError == "timeout" && errors.quality.skippedRows == 0,
                  "Один ответ с несколькими PID посчитан дважды или ноль принят за пропуск")
        let burst = try load([
            header,
            "a,0,0C,rpm,,rpm,NO DATA",
            "b,9,23,rail,,kPa,Нет однозначного CAN-ответа 7E8",
            "c,10,0C,rpm,,rpm,CAN ERROR",
            "c,10,10,maf,,g/s,CAN ERROR",
            "d,18,0C,rpm,,rpm,timeout",
            "e,19,0C,rpm,,rpm,timeout"
        ]).quality
        try check(burst.affectedPackets == 5 && burst.canErrorPackets == 1
                  && burst.worstTenSeconds?.packets == 3 && burst.worstTenSeconds?.start == 9
                  && burst.worstTenSeconds?.channel == .rail,
                  "Скользящее окно без exchange_id, граница 10 с и точная метка CAN ERROR")
        let report = try load([
            header + ",exchange_id,response_time_ms",
            "a,0,0C,rpm,1500,rpm,ok,1,100",
            "a,0,23,rail,15000,kPa,ok,1,100",
            "b,0.5,23,rail,10000,kPa,ok,2,200",
            "c,1,23,rail,,kPa,timeout,3,"
        ])
        try check(report.quality.medianResponseMS == 150 && report.quality.p95ResponseMS == 200
                  && report.cadence.first { $0.channel == .rail }?.invalidCount == 1
                  && report.analysis?.events.first?.kind == .pressure
                  && report.analysis?.events.first?.focus == 0.5 && report.analysis?.events.count == 1,
                  "Статистика группового ответа и автоматический разбор давления из CSV")
        try check(saved.series[.lambda]?.count == 1 && saved.reading(.lambda, at: 0.125) == 0.99,
                  "Измеренная λ должна появиться в пакете один раз")
        try check(saved.reading(.rail, at: 0.125) == 123.4 && saved.reading(.rail, at: 1.5) == nil,
                  "Перевод давления и нечисловое показание")
        try check(saved.peak?.time == 0.125 && saved.peak?.value == 98.4
                  && saved.series[.power]?.count == 2 && saved.series[.power]?.last?.value == nil,
                  "Сохранённая оценка мощности и статус")
        try check(saved.reading(.rpm, at: 1.125) == 2800 && saved.reading(.rpm, at: 1.126) == nil
                  && saved.reading(.rpm, at: 0) == nil, "Границы свежести и будущие измерения")

        let legacy = try load([
            header,
            "a,0,10,maf,50,g/s,ok",
            "a,0,24,oxygen,1.0,ratio,ok",
            "a,0,0C,rpm,2200,rpm,ok",
            "b,0.2,5E,fuel,10,L/h,ok",
            "c,0.3,0C,rpm,800,rpm,ok",
            "d,0.4,0D,speed,2,km/h,ok",
            "e,0.5,5E,fuel,0,L/h,ok",
            "f,0.6,5E,fuel,3276.75,L/h,ok",
            "g,1.61,0C,rpm,2800,rpm,ok"
        ])
        func near(_ actual: Double?, _ expected: Double) -> Bool {
            guard let actual else { return false }
            return abs(actual - expected) < 1e-9
        }
        let airPS = 50.0 / 14.7 * 43 * 0.30 / 0.73549875
        let fuelPS = 10.0 * 745 / 3600 * 43 * 0.30 / 0.73549875
        try check(legacy.reconstructedPower && legacy.series[.power]?.count == 7
                  && near(legacy.reading(.power, at: 0), airPS)
                  && near(legacy.reading(.power, at: 0.2), fuelPS), "Восстановление мощности по двум моделям")
        try check(legacy.reading(.power, at: 0.3) == nil && near(legacy.reading(.power, at: 0.4), fuelPS)
                  && legacy.reading(.power, at: 0.5) == nil && near(legacy.reading(.power, at: 0.6), airPS)
                  && legacy.reading(.power, at: 1.61) == nil, "Малые обороты, отсечка, предел шкалы и старые данные")

        let asynchronous = try load([
            header + ",power_estimate_ps,power_source,power_status",
            "a,0,10,maf,200,g/s,ok,180,maf_lambda,ok",
            "b,0.60,34,oxygen,0.75,ratio,ok,330,maf_lambda,ok",
            "c,0.72,10,maf,180,g/s,ok,290,maf_lambda,ok",
            "d,0.97,34,oxygen,0.80,ratio,ok,285.123,maf_lambda,ok",
            "e,0.971,34,oxygen,0.79,ratio,ok,320,maf_lambda,ok",
            "f,0.98,5E,fuel,70,L/h,ok,250,fuel_rate,ok",
            "g,0.99,0C,rpm,5000,rpm,ok,240,,ok",
            "h,1.00,10,maf,655.35,g/s,ok,330,maf_lambda,ok",
            "i,1.02,10,maf,150,g/s,ok,210,maf_lambda,ok",
            "j,2.03,0C,rpm,4000,rpm,ok,300,maf_lambda,ok",
            "k,2.04,34,oxygen,,ratio,no_data,310,maf_lambda,ok",
            "l,2.05,10,maf,120,g/s,ok,300,maf_lambda,ok"
        ])
        try check(asynchronous.peak?.time == 0.72 && asynchronous.peak?.value == 290
                  && asynchronous.reading(.power, at: 0) == nil && asynchronous.reading(.power, at: 0.60) == nil,
                  "Архивный пик MAF/λ требует двух подходящих измерений")
        try check(asynchronous.reading(.power, at: 0.97) == 285.123 && asynchronous.reading(.power, at: 0.971) == nil
                  && asynchronous.reading(.power, at: 0.98) == 250 && asynchronous.reading(.power, at: 0.99) == 240,
                  "Граница 250 мс, независимый расход и неизвестный источник")
        try check(asynchronous.reading(.power, at: 1.00) == nil && asynchronous.reading(.power, at: 1.02) == 210
                  && asynchronous.reading(.power, at: 2.03) == nil && asynchronous.reading(.power, at: 2.05) == nil,
                  "Предел шкалы MAF, давность пары и недоступный кислородный датчик")

        let splitLegacy = try load([
            header,
            "a,0,0C,rpm,4000,rpm,ok",
            "a,0,10,maf,50,g/s,ok",
            "b,0.251,34,oxygen,1.0,ratio,ok",
            "c,0.501,10,maf,50,g/s,ok"
        ])
        try check(splitLegacy.reading(.power, at: 0.251) == nil && near(splitLegacy.reading(.power, at: 0.501), airPS),
                  "В старом CSV применяется тот же предел расхождения MAF и λ")
        let noPower = try load([header, "a,0,0D,speed,0,km/h,ok", "b,0.2,0C,rpm,800,rpm,ok"])
        try check(!noPower.reconstructedPower && noPower.peak == nil && noPower.rowCount == 2,
                  "Пустая оценка мощности не должна считаться восстановленной")

        for invalid in [[], [header], ["pid,pid"], [header, "x,NaN,0C,x,5,rpm,ok"]] {
            do { _ = try load(invalid) } catch { continue }
            throw CheckFailure("Пустой или повреждённый архив принят")
        }
        let catalog = folder.appendingPathComponent("archive")
        let inventory = catalog.appendingPathComponent("obd_inventory/measurements.csv")
        try FileManager.default.createDirectory(at: inventory.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try "timestamp_utc,command,result,unit,status".write(to: inventory, atomically: true, encoding: .utf8)
        let foreign = catalog.appendingPathComponent("oil.csv")
        try "date,liters\n2026-01-01,1.0".write(to: foreign, atomically: true, encoding: .utf8)
        let trip = catalog.appendingPathComponent("trip.csv")
        // Scanning the catalog should not decode the malformed body.
        try (header + "\ninvalid\"quote").write(to: trip, atomically: true, encoding: .utf8)
        let entries = try TripEntry.list(at: catalog)
        try check(entries.count == 1 && entries.first?.file == trip.standardizedFileURL,
                  "Каталог должен включать только файлы с телеметрическим заголовком")
        let explicit = try TripEntry.list(at: inventory)
        try check(explicit.count == 1, "Выбранный явно CSV передаётся загрузчику")
        try check(explicit[0].vehicle == .unspecified, "В записи без отметки автомобиль неизвестен")
        do {
            _ = try TripData.load(inventory)
            throw CheckFailure("Прочитан посторонний формат")
        } catch let error as LocalizedError {
            try check(error.errorDescription?.contains("заголовка") == true, "Нет пояснения формата CSV")
        }

        let row = "a,0,0D,speed,0,km/h,ok"
        let swiftSimulation = header + ",simulation\r\n" + row + ",true\r\n"
        try swiftSimulation.write(to: trip, atomically: true, encoding: .utf8)
        let imported = try TripEntry.list(at: catalog)
        try check(imported.count == 1 && imported[0].simulated && imported[0].vehicle == .unspecified
                  && (try TripData.load(trip)).afmSimulated, "Отдельный CSV симуляции без meta.json")
        let oldSimulation = header + ",timestamp_source\r\nx,0,0D,speed,,km/h,error,host_error\r\n" + row + ",simulated"
        try oldSimulation.write(to: trip, atomically: true, encoding: .utf8)
        try check(TripEntry(file: trip).simulated && (try TripData.load(trip)).afmSimulated,
                  "Старая симуляция без префикса SIM_ и колонки simulation")
        let prefixed = folder.appendingPathComponent("SIM_demo/measurements.csv")
        try FileManager.default.createDirectory(at: prefixed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (header + "\n" + row).write(to: prefixed, atomically: true, encoding: .utf8)
        try check(TripEntry(file: prefixed).simulated && (try TripData.load(prefixed)).afmSimulated,
                  "Старая симуляция без meta.json и без колонки источника")

        let metaURL = catalog.appendingPathComponent("meta.json")
        try Data(#"{"simulation":true,"vehicle":"escalade","profile":"basic","started_utc":"2020-01-01T12:00:00Z"}"#.utf8)
            .write(to: metaURL)
        try (header + "\n" + row).write(to: trip, atomically: true, encoding: .utf8)
        let standalone = TripEntry(file: trip)
        let standaloneData = try TripData.load(trip)
        try check(standalone.profile == "trip" && standalone.vehicle == .unspecified && !standalone.simulated
                  && !standaloneData.afmSimulated && standaloneData.afm == nil && standaloneData.rowCount == 1,
                  "Произвольный CSV не должен наследовать метаданные соседней поездки")
        let native = catalog.appendingPathComponent("measurements.csv")
        try (header + "\n" + row).write(to: native, atomically: true, encoding: .utf8)
        let simulatedEntry = TripEntry(file: native)
        try check(simulatedEntry.vehicle == .escalade && simulatedEntry.simulated
                  && simulatedEntry.profile == "Основные параметры" && simulatedEntry.date != standalone.date,
                  "Архив различает метку автомобиля и источник данных")
        let sidecar = catalog.appendingPathComponent("afm.csv")
        try "timestamp_utc,elapsed_s,mode,source\n".write(to: sidecar, atomically: true, encoding: .utf8)
        let sidecarEntry = TripEntry(file: sidecar)
        try check(sidecarEntry.vehicle == .escalade && sidecarEntry.simulated && sidecarEntry.date == simulatedEntry.date,
                  "Журнал AFM ссылается на метаданные своей поездки")
        try Data(#"{"simulation":false,"vehicle":"escalade"}"#.utf8).write(to: metaURL)
        try swiftSimulation.write(to: native, atomically: true, encoding: .utf8)
        try check(TripEntry(file: native).simulated && TripEntry(file: sidecar).simulated
                  && (try TripData.load(sidecar)).afmSimulated, "Метка симуляции важнее противоречивого meta.json")
        try "timestamp_utc,elapsed_s,mode,source\n2026-01-01T12:00:00.123456Z,1,V4,cluster_manual\n"
            .write(to: sidecar, atomically: true, encoding: .utf8)
        let mixed = try TripData.load(native)
        try check(mixed.afmError != nil && mixed.afm?.events.isEmpty == true && mixed.duration == 0,
                  "Ручной журнал AFM не смешивается с синтетическими измерениями")
        try "elapsed_s,Cylinder Mode,source\n0,V4,simulation".write(to: native, atomically: true, encoding: .utf8)
        let scanner = TripEntry(file: native)
        try check(scanner.vehicle == .unspecified && scanner.simulated && (try TripData.load(native)).externalAFM,
                  "CSV сканера с именем measurements.csv не принадлежит соседнему meta.json")
        print("TripData checks passed")
    }
}
