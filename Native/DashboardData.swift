import Foundation

struct DashboardPacketTime {
    enum Source: String {
        case hostReceived = "host_received", hostFinished = "host_finished", hostError = "host_error"
        case transportFinished = "transport_finished", simulated, logged

        var label: String {
            switch self {
            case .hostReceived: return "Приём на Mac"
            case .hostFinished: return "Завершение на Mac"
            case .hostError: return "Ошибка на Mac"
            case .transportFinished: return "Завершение обмена"
            case .simulated: return "Время симуляции"
            case .logged: return "Время записи"
            }
        }
    }

    let elapsed: Double
    let utcMicroseconds: Int64?
    let source: Source
    let fractionalDigits: Int

    func formatted(in zone: TimeZone = .autoupdatingCurrent) -> String? {
        guard let utcMicroseconds else { return nil }
        let remainder = utcMicroseconds % 1_000_000
        let whole = utcMicroseconds / 1_000_000 - (remainder < 0 ? 1 : 0)
        let micros = remainder < 0 ? remainder + 1_000_000 : remainder
        let date = Date(timeIntervalSince1970: Double(whole))
        let style = Date.FormatStyle(locale: Locale(identifier: "ru_RU"), timeZone: zone)
            .year().month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)
        var text = date.formatted(style)
        if fractionalDigits > 0 { text += "," + String(format: "%06d", micros).prefix(fractionalDigits) }
        let offset = zone.secondsFromGMT(for: date)
        if offset == 0 { return text + " UTC" }
        return text + " UTC" + (offset >= 0 ? "+" : "−") +
            String(format: "%02d:%02d", abs(offset) / 3600, abs(offset) % 3600 / 60)
    }
}

struct DashChannel: Identifiable, CaseIterable, Hashable {
    let id: Int
    let title: String
    let unit: String
    let decimals: Int
    let scale: Double

    private init(_ id: Int, _ title: String, _ unit: String, _ decimals: Int = 0, _ scale: Double = 1) {
        self.id = id
        self.title = title
        self.unit = unit
        self.decimals = decimals
        self.scale = scale
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    static let power = Self(-1, "Расчётная мощность", "л.с.")
    static let mafFuel = Self(-2, "Расход топлива по MAF и λ", "л/ч", 2)
    static let airPerRevolution = Self(-3, "Воздух за оборот", "г/об", 3)
    static let rpm = Self(0x0C, "Обороты двигателя", "об/мин")
    static let lambda = Self(0x34, "Измеренная λ", "", 3)
    static let rail = Self(0x23, "Давление в рампе", "бар", 1, 0.01)
    static let railAbsolute = Self(0x59, "Абсолютное давление в рампе", "бар абс.", 1, 0.01)
    static let maf = Self(0x10, "Расход воздуха", "г/с", 2)
    static let commandedLambda = Self(0x44, "Заданная λ", "", 3)
    static let speed = Self(0x0D, "Скорость", "км/ч")
    static let coolant = Self(0x05, "Температура охлаждающей жидкости", "°C")
    static let throttle = Self(0x11, "Положение дросселя", "%", 1)
    static let stft = Self(0x06, "Краткосрочная коррекция B1", "%", 1)
    static let ltft = Self(0x07, "Долгосрочная коррекция B1", "%", 1)
    static let stftB2 = Self(0x08, "Краткосрочная коррекция B2", "%", 1)
    static let ltftB2 = Self(0x09, "Долгосрочная коррекция B2", "%", 1)
    static let fuelRate = Self(0x5E, "Расход топлива ЭБУ", "л/ч", 2)
    static let fuelPressure = Self(0x0A, "Давление топлива · PID 0A", "бар", 2, 0.01)
    static let o2B1S1 = Self(0x14, "Напряжение датчика O₂ B1S1", "В", 3)
    static let o2B1S2 = Self(0x15, "Напряжение датчика O₂ B1S2", "В", 3)
    static let o2B2S1 = Self(0x18, "Напряжение датчика O₂ B2S1", "В", 3)
    static let o2B2S2 = Self(0x19, "Напряжение датчика O₂ B2S2", "В", 3)
    static let catalystB1 = Self(0x3C, "Температура катализатора B1S1", "°C", 1)
    static let catalystB2 = Self(0x3D, "Температура катализатора B2S1", "°C", 1)
    static let driverTorque = Self(0x61, "Запрос момента водителем", "%")
    static let actualTorque = Self(0x62, "Момент двигателя по ЭБУ", "%")
    static let referenceTorque = Self(0x63, "Опорный момент двигателя", "Н·м")

    // Both Mode 06 tests share the MID in the CSV. Keep the existing cycle
    // channel IDs and append TID 0B only to the internal ID of each EWMA.
    private static let averages = (1...8).map {
        Self(((0x06A1 + $0) << 8) | 0x0B, "Пропуски · EWMA · цилиндр \($0)", "")
    }

    static let allCases: [Self] = [
        power, rpm, lambda, rail, maf, airPerRevolution, commandedLambda, speed, throttle, stft, stftB2, ltft, ltftB2, mafFuel, fuelRate,
        Self(0x01, "Check Engine", "0/1"),
        Self(0x03, "Статус топливной системы", "маска"),
        Self(0x04, "Расчётная нагрузка", "%", 1),
        coolant,
        fuelPressure,
        Self(0x0B, "Давление во впуске", "кПа абс."),
        Self(0x0E, "Угол опережения зажигания", "°", 1),
        Self(0x0F, "Температура воздуха на впуске", "°C"),
        Self(0x13, "Расположение датчиков кислорода", "маска"),
        o2B1S1, o2B2S1, o2B1S2, o2B2S2,
        Self(0x1C, "Стандарт OBD", "код"),
        Self(0x1F, "Время работы двигателя", "с"),
        Self(0x21, "Пробег с Check Engine", "км"),
        Self(0x2E, "Команда продувки адсорбера", "%", 1),
        Self(0x2F, "Уровень топлива", "%", 1),
        Self(0x30, "Прогревы после сброса", ""),
        Self(0x31, "Пробег после сброса", "км"),
        Self(0x32, "Давление паров топлива · EVAP", "Па", 2),
        Self(0x33, "Атмосферное давление", "кПа абс."),
        catalystB1, catalystB2,
        Self(0x41, "Готовность мониторов за цикл", "маска"),
        Self(0x42, "Напряжение ЭБУ", "В", 2),
        Self(0x43, "Абсолютная нагрузка", "%", 1),
        Self(0x45, "Относительное положение дросселя", "%", 1),
        Self(0x46, "Наружная температура", "°C"),
        Self(0x47, "Положение дросселя B", "%", 1),
        Self(0x49, "Положение педали D", "%", 1),
        Self(0x4A, "Положение педали E", "%", 1),
        Self(0x4C, "Команда привода дросселя", "%", 1),
        Self(0x51, "Вид топлива", "код"),
        Self(0x56, "Вторичная коррекция смеси B1", "%", 1),
        railAbsolute, Self(0x5C, "Температура масла двигателя", "°C"),
        driverTorque, actualTorque, referenceTorque
    ] + (1...8).map { Self(0x06A1 + $0, "Пропуски за цикл · цилиндр \($0)", "") } + averages

    private static let known = Dictionary(uniqueKeysWithValues: allCases.map { ($0.id, $0) })

    static func from(pid: Int) -> Self? { from(pid: pid, name: "", unit: "") }

    static func from(pid: Int, name: String, unit: String) -> Self? {
        if pid == 0x24 { return .lambda }
        if name.hasPrefix("misfires_ewma_") {
            guard (0x06A2...0x06A9).contains(pid), name == "misfires_ewma_cyl_\(pid - 0x06A1)" else { return nil }
            return averages[pid - 0x06A2]
        }
        if let existing = known[pid] { return existing }
        guard pid >= 0 else { return nil }
        let hex = String(pid, radix: 16, uppercase: true)
        return Self(pid, name.isEmpty ? "PID " + (hex.count == 1 ? "0" : "") + hex : name, unit, 2)
    }

    var isSessionConstant: Bool { [0x13, 0x1C, 0x51, 0x63].contains(id) }

    var explanation: String? {
        switch self {
        case .airPerRevolution: return "MAF × 60 / об/мин. Используются обороты на момент замера расхода воздуха или до 0,25 с раньше. По этому показателю нельзя однозначно определить V4 или V8."
        case .mafFuel: return "MAF / (14,7 × λ). Если широкополосного датчика нет, берётся λ, заданная ЭБУ. При торможении двигателем оценка завышена."
        case .fuelPressure: return "Избыточное давление по PID 0A. Место измерения зависит от автомобиля."
        case .o2B1S1, .o2B1S2, .o2B2S1, .o2B2S2:
            return "Напряжение датчика O₂. B обозначает ряд цилиндров, S — номер датчика. Для расчёта λ не используется."
        case .driverTorque, .actualTorque: return "Доля опорного момента двигателя, указанного ЭБУ в PID 63."
        default:
            return Self.averages.contains(self)
                ? "Взвешенное скользящее среднее по данным ЭБУ (Mode 06, TID 0B). Счётчик за цикл показан отдельно."
                : nil
        }
    }
}

/// The live session owns mutation on its actor. Views may retain this handle
/// between refreshes. A loaded archive is populated before it is published.
struct DashboardSnapshot {
    private final class Storage {
        var series: [DashChannel: [Sample]] = [:]
        var indices: [DashChannel: Index] = [:]
        var revision = 0
        var mode01: Set<Int>?
        var packets: [DashboardPacketTime] = []
        var rpmForAir: Sample?
    }
    private struct Summary {
        var count = 0
        var minimum = Double.infinity
        var mean = 0.0
        var peak: Sample?
        var lastValid: Sample?

        mutating func include(_ sample: Sample) {
            guard let value = sample.value else { return }
            count += 1
            minimum = min(minimum, value)
            if value > (peak?.value ?? -.infinity) { peak = sample }
            let delta = value - mean
            mean = delta.isFinite ? mean + delta / Double(count)
                : mean * (1 - 1 / Double(count)) + value / Double(count)
            lastValid = sample
        }
    }
    private struct Index {
        var total = Summary()
        var checkpoints: [Summary] = []
        mutating func append(_ sample: Sample, count: Int) {
            total.include(sample)
            if count.isMultiple(of: DashboardSnapshot.stride) { checkpoints.append(total) }
        }
    }
    private static let stride = 64
    private let storage = Storage()
    var series: [DashChannel: [Sample]] { storage.series }
    var revision: Int { storage.revision }

    /// Call before appending the readings from one reply (including a failed reply).
    func notePacket(at elapsed: Double, utcMicroseconds: Int64?, source: String? = nil, fractionalDigits: Int = 6) {
        guard elapsed.isFinite, elapsed >= (storage.packets.last?.elapsed ?? 0) else { return }
        let origin = source.flatMap(DashboardPacketTime.Source.init(rawValue:)) ?? .logged
        storage.packets.append(DashboardPacketTime(elapsed: elapsed, utcMicroseconds: utcMicroseconds, source: origin,
                                                   fractionalDigits: min(6, max(0, fractionalDigits))))
    }

    /// Last packet at/before the cursor on the monotonic timeline. Wall time can jump.
    func packet(at cursor: Double) -> DashboardPacketTime? {
        guard cursor.isFinite else { return nil }
        var low = 0, high = storage.packets.count
        while low < high {
            let mid = low + (high - low) / 2
            if storage.packets[mid].elapsed <= cursor { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? storage.packets[low - 1] : nil
    }

    /// Resolves the packet that supplied this point, even when elapsed times coincide.
    func packet(for sample: Sample) -> DashboardPacketTime? {
        guard let index = sample.packetIndex, storage.packets.indices.contains(index),
              storage.packets[index].elapsed == sample.time else { return nil }
        return storage.packets[index]
    }
    func setSupportedMode01(_ pids: Set<Int>) {
        storage.mode01 = pids
    }

    func supported(_ channel: DashChannel) -> Bool? {
        guard (0...255).contains(channel.id), let pids = storage.mode01 else { return nil }
        if channel == .lambda { return pids.contains(0x24) || pids.contains(0x34) }
        return pids.contains(channel.id)
    }

    var channels: [DashChannel] {
        let recorded = storage.series.keys
        let known = DashChannel.allCases.filter { recorded.contains($0) }
        let additional = Set(recorded).subtracting(known).sorted { $0.id < $1.id }
        return known + additional
    }

    /// Overlay only recorded series with the same unit and a comparable meaning.
    func companion(for channel: DashChannel) -> DashChannel? {
        let pair: DashChannel
        switch channel {
        case .lambda: pair = .commandedLambda
        case .commandedLambda: pair = .lambda
        case .stft: pair = storage.series[.stftB2] == nil ? .ltft : .stftB2
        case .ltft: pair = storage.series[.ltftB2] == nil ? .stft : .ltftB2
        case .stftB2: pair = .stft
        case .ltftB2: pair = .ltft
        case .mafFuel: pair = .fuelRate
        case .fuelRate: pair = .mafFuel
        case .o2B1S1: pair = .o2B2S1
        case .o2B2S1: pair = .o2B1S1
        case .o2B1S2: pair = .o2B2S2
        case .o2B2S2: pair = .o2B1S2
        case .catalystB1: pair = .catalystB2
        case .catalystB2: pair = .catalystB1
        case .driverTorque: pair = .actualTorque
        case .actualTorque: pair = .driverTorque
        default: return nil
        }
        return storage.series[pair] == nil ? nil : pair
    }

    /// Reserve live cards from the poll plan so the grid stays put while the
    /// first replies arrive. For a saved trip, only the recorded series matter.
    func defaultCharts(live: Bool, profile: OBDProfile?) -> [DashChannel] {
        var available: [DashChannel]
        if live {
            if let ids = profile?.pids(supported: storage.mode01) {
                var seen = Set<DashChannel>()
                available = ids.filter { storage.mode01?.contains($0) ?? true }
                    .compactMap { DashChannel.from(pid: $0) }.filter { seen.insert($0).inserted }
            } else if storage.mode01 != nil {
                available = DashChannel.allCases.filter { supported($0) == true }
            } else {
                return [.rpm, .lambda, .rail, .power, .mafFuel, .ltft]
            }
            if available.contains(.maf) && (available.contains(.lambda) || available.contains(.commandedLambda)) { available.append(.mafFuel) }
            if available.contains(.rpm) && (available.contains(.mafFuel) || available.contains(.fuelRate)) {
                available.append(.power)
            }
            if available.contains(.rpm) && available.contains(.maf) {
                available.append(.airPerRevolution)
            }
        } else {
            available = channels.filter { $0.id >= 0 || peak($0) != nil }
        }
        let rail: DashChannel = available.contains(.rail) ? .rail : .railAbsolute
        let preferred: [DashChannel]
        if profile == .thermostat {
            preferred = [0x05, 0x0C, 0x0D, 0x0F, 0x46, 0x04, 0x1F, 0x42, 0x10].compactMap { DashChannel.from(pid: $0) }
        } else if live, let profile, profile != .analysis {
            switch profile {
            case .fuel: preferred = [.rpm, .lambda, .stft, .ltft, .power, .fuelRate, .mafFuel, .maf]
            case .extended: preferred = [.rpm, .lambda, rail, .commandedLambda, .throttle]
            default: preferred = []
            }
        } else if available.contains(.stftB2) || available.contains(.ltftB2) {
            preferred = [.rpm, .stft, .ltft, rail, .maf, .power, .airPerRevolution, .actualTorque, .speed, .throttle]
        } else {
            preferred = [.rpm, .lambda, rail, .power, .mafFuel, .ltft]
        }
        let ranked = preferred.filter(available.contains) + available.filter { !preferred.contains($0) }
        return Array(ranked.prefix(6))
    }

    /// A display-only tolerance. Use recent intervals up to the cursor, never
    /// future measurements. A single delayed reply cannot establish slow polling.
    func displayAgeLimit(_ channel: DashChannel, at cursor: Double) -> Double {
        guard channel.id >= 0, let rows = storage.series[channel] else { return 1 }
        let end = bound(rows, cursor, inclusive: true)
        return Self.cadenceLimit(rows, end: end)
    }

    private static func cadenceLimit(_ rows: [Sample], end: Int) -> Double {
        guard end >= 3 else { return 1 }
        var intervals = [Double]()
        for i in max(1, end - 9)..<end {
            let delta = rows[i].time - rows[i - 1].time
            if delta > 0 { intervals.append(delta) }
        }
        guard intervals.count >= 2 else { return 1 }
        intervals.sort()
        return max(1, 1.6 * intervals[(intervals.count - 1) / 2])
    }

    static func joinsPrevious(_ rows: [Sample], at index: Int, channel: DashChannel, liveLimit: Double?) -> Bool {
        guard index > 0, rows[index].value != nil, rows[index - 1].value != nil else { return false }
        let delay = rows[index].time - rows[index - 1].time
        if delay <= 1 { return true }
        guard channel.id >= 0 else { return false }
        // A live window may have only two samples of a slow channel. For an
        // archive, use the local cadence rather than the cadence at trip end.
        let limit = rows.count < 3 ? (liveLimit ?? 1) : cadenceLimit(rows, end: max(3, index + 1))
        return delay <= limit
    }

    mutating func append(_ sample: Sample, to channel: DashChannel) {
        guard sample.time.isFinite, sample.time >= 0,
              sample.time >= (storage.series[channel]?.last?.time ?? 0) else { return }
        let packetIndex = storage.packets.last?.elapsed == sample.time ? storage.packets.count - 1 : nil
        let point = Sample(time: sample.time, value: sample.value.flatMap { $0.isFinite ? $0 : nil }, packetIndex: packetIndex)
        storage.series[channel, default: []].append(point)
        let count = storage.series[channel]!.count
        storage.indices[channel, default: Index()].append(point, count: count)
        storage.revision += 1
    }

    /// Call once after the whole packet so MAF and RPM may appear in either
    /// order. A failed input breaks the plot and requires a new RPM sample.
    mutating func updateAirPerRevolution() {
        guard let packet = storage.packets.indices.last else { return }
        let rpm = storage.series[.rpm]?.last
        if let rpm, rpm.packetIndex == packet {
            storage.rpmForAir = rpm.value.map { $0 > 0 } == true ? rpm : nil
        }
        guard let maf = storage.series[.maf]?.last, maf.packetIndex == packet else {
            if let rpm, rpm.packetIndex == packet, storage.rpmForAir == nil,
               storage.series[.airPerRevolution]?.last?.value != nil {
                append(Sample(time: rpm.time, value: nil), to: .airPerRevolution)
            }
            return
        }
        var grams: Double?
        if let flow = maf.value, (0..<655.35).contains(flow),
           let speed = storage.rpmForAir, let rotations = speed.value,
           speed.time <= maf.time, maf.time - speed.time <= 0.250 + 1e-9 {
            grams = flow * 60 / rotations
        } else {
            storage.rpmForAir = nil
        }
        append(Sample(time: maf.time, value: grams), to: .airPerRevolution)
    }

    private func bound(_ samples: [Sample], _ time: Double, inclusive: Bool) -> Int {
        var low = 0, high = samples.count
        while low < high {
            let mid = low + (high - low) / 2
            if samples[mid].time < time || (inclusive && samples[mid].time == time) {
                low = mid + 1
            } else { high = mid }
        }
        return low
    }

    /// A bounded copy for live plots; retaining it won't copy the full history on the next append.
    func samples(_ channel: DashChannel, from start: Double, through end: Double) -> [Sample] {
        guard start <= end, let rows = storage.series[channel] else { return [] }
        return Array(rows[bound(rows, start, inclusive: false)..<bound(rows, end, inclusive: true)])
    }

    func lastSample(_ channel: DashChannel, at cursor: Double) -> Sample? {
        guard cursor.isFinite, let rows = storage.series[channel] else { return nil }
        let end = bound(rows, cursor, inclusive: true)
        return end > 0 ? rows[end - 1] : nil
    }

    private func summary(_ channel: DashChannel, through cursor: Double?) -> Summary? {
        guard let index = storage.indices[channel], let rows = storage.series[channel] else { return nil }
        guard let cursor else { return index.total }
        guard cursor.isFinite else { return nil }
        if let last = rows.last, cursor >= last.time { return index.total }
        let end = bound(rows, cursor, inclusive: true)
        let blocks = end / Self.stride
        var result = blocks == 0 ? Summary() : index.checkpoints[blocks - 1]
        for point in rows[(blocks * Self.stride)..<end] { result.include(point) }
        return result
    }

    func stats(_ channel: DashChannel, through cursor: Double? = nil) -> (min: Double, max: Double, mean: Double)? {
        guard let result = summary(channel, through: cursor), let maximum = result.peak?.value else { return nil }
        return (result.minimum, maximum, result.mean)
    }

    func peak(_ channel: DashChannel, through cursor: Double? = nil) -> Sample? {
        summary(channel, through: cursor)?.peak
    }

    func lastValid(_ channel: DashChannel, at cursor: Double) -> Sample? {
        summary(channel, through: cursor)?.lastValid
    }
}
