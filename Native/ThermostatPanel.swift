import SwiftUI

struct ThermostatPanel: View {
    let snapshot: DashboardSnapshot
    let vehicle: TripVehicle
    let live: Bool
    let simulated: Bool
    let select: ((DashboardFocus) -> Void)?
    // DashboardSnapshot uses shared storage. Capture a changing value so
    // SwiftUI can invalidate this card while the storage identity is stable.
    private let frame: Double

    init(snapshot: DashboardSnapshot, vehicle: TripVehicle, live: Bool, simulated: Bool,
         select: ((DashboardFocus) -> Void)? = nil) {
        self.snapshot = snapshot
        self.vehicle = vehicle
        self.live = live
        self.simulated = simulated
        self.select = select
        if live, let packet = snapshot.packet(at: .greatestFiniteMagnitude) {
            frame = packet.elapsed.rounded(.down)
        } else {
            frame = Double(snapshot.revision)
        }
    }

    var body: some View {
        let result = ThermostatAnalysis(snapshot: snapshot, vehicle: vehicle)
        let started = result.running || result.stopped
        let demo = simulated || result.simulated
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Label("Термостат", systemImage: "thermometer.medium")
                    .font(.headline).foregroundStyle(DashInk.mint)
                Text(started || live ? result.status : "Запуск не зафиксирован").fontWeight(.medium)
                Spacer(minLength: 0)
                if demo { Text("Ускоренная симуляция").foregroundStyle(.orange).font(.caption) }
                if let elapsed = result.elapsed {
                    Text(dashClock(elapsed)).font(.headline.monospacedDigit())
                        .help("Наблюдаемое время от первого чтения оборотов работающего двигателя до остановки или конца наблюдения.")
                }
            }
            if started {
                HStack(spacing: 12) {
                    metric(result.stale ? "Последняя ОЖ" : "ОЖ", degrees(result.lastCoolant), tint: result.stale ? .orange : DashInk.mint)
                    metric("Максимум", degrees(result.peak))
                    metric("За 2 мин", range(result.recent))
                    metric("На ходу", range(result.moving))
                    if !demo {
                        metric("Средний темп", result.rate.map { dashNumber($0, 1) + " °C/мин" } ?? "—")
                    }
                }
                .help("ОЖ — охлаждающая жидкость. Диапазон за последние две минуты требует непрерывных замеров. На ходу учтены замеры со скоростью выше нуля давностью до 3 с. Средний темп от запуска доступен через минуту.")
                if let observed = result.observed, let peak = result.peak, result.curve.count > 1 {
                    WarmupCurve(window: observed, samples: result.curve, peak: peak,
                                markers: Array(result.crossings.values)).frame(height: 110)
                }
                if result.startTime != nil, result.initialCoolant != nil {
                    thresholds(result, demo: demo)
                }
            }
            if !started || result.startTime != nil {
                HStack(spacing: 14) {
                    Text("До запуска").fontWeight(.medium)
                    Text("ОЖ  " + degrees(result.initialCoolant))
                    Text("Впуск  " + degrees(result.intake))
                    Text("Снаружи  " + degrees(result.ambient))
                    Spacer(minLength: 0)
                    if let ect = result.initialCoolant, let reference = result.intake ?? result.ambient {
                        Text((result.intake != nil ? "Δ к впуску  " : "Δ к наружной  ") + degrees(ect - reference))
                    }
                }
                .font(.callout.monospacedDigit()).foregroundStyle(DashInk.muted)
            }
            if result.interrupted {
                Label("В измерениях есть разрывы. Время перехода через порог внутри разрыва неизвестно.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            Text(guidance(result, demo: demo)).foregroundStyle(DashInk.muted).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if result.start != .waiting {
                Text("Ориентиры приложения для холодного старта — ОЖ ниже 40 °C и разница с доступными датчиками воздуха до 10 °C.")
                    .font(.caption).foregroundStyle(DashInk.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(DashInk.panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(DashInk.border))
        .foregroundStyle(DashInk.text)
    }

    private func degrees(_ value: Double?) -> String {
        value.map { dashNumber($0, 0) + " °C" } ?? "—"
    }

    private func range(_ band: ClosedRange<Double>?) -> String {
        guard let band else { return "—" }
        if band.lowerBound == band.upperBound { return degrees(band.lowerBound) }
        return dashNumber(band.lowerBound, 0) + "…" + degrees(band.upperBound)
    }

    private func metric(_ title: String, _ reading: String, tint: Color = DashInk.text) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(DashInk.muted)
            Text(reading).font(.system(size: 19, weight: .medium).monospacedDigit())
                .foregroundStyle(tint).lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func thresholds(_ result: ThermostatAnalysis, demo: Bool) -> some View {
        let times = result.milestones
        return HStack(spacing: 6) {
            ForEach(ThermostatAnalysis.thresholds, id: \.self) { mark in
                let point = result.crossings[mark]
                let at = times[mark]
                let reached = (result.peak ?? -.infinity) >= Double(mark)
                let active = reached && at != nil
                let badge = HStack(spacing: 6) {
                    Text("\(mark)°").fontWeight(.semibold)
                    Text(at.map { dashClock($0, precise: demo) } ?? (reached ? "нет времени" : "—"))
                        .font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8)
                }
                .padding(.vertical, 7).frame(maxWidth: .infinity)
                .foregroundStyle(active ? DashInk.mint : DashInk.muted)
                .background(active ? DashInk.mint.opacity(0.11) : DashInk.grid, in: RoundedRectangle(cornerRadius: 6))
                if let select, let point {
                    Button { select(DashboardFocus(time: point.time, channel: .coolant)) } label: {
                        badge.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Перейти на графиках к первому замеру от \(mark) °C")
                } else {
                    badge
                }
            }
        }
        .help("Время от первого рабочего замера оборотов до первого замера ОЖ на уровне порога или выше. Время неизвестно, если исходная температура уже достигла порога или переход мог попасть в разрыв.")
    }

    private func guidance(_ result: ThermostatAnalysis, demo: Bool) -> String {
        if demo { return "Ускоренный сценарий. Интервалы показывают время записи на Mac и непригодны для оценки реального прогрева." }
        let started = result.running || result.stopped
        if !started && !live { return "Не удалось наблюдать работающий двигатель. Для проверки нужны обороты и температура ОЖ до и после запуска." }
        let caution = "В мороз отопитель может замедлять прогрев. По OBD нельзя установить номинал или подтвердить поломку термостата."
        switch result.start {
        case .waiting:
            return "После длительной стоянки включите зажигание без запуска двигателя. Дождитесь записи нулевых оборотов и исходных температур."
        case .awaitingAir:
            return "Оставьте зажигание включённым до получения показаний всех доступных датчиков воздуха."
        case .cranking:
            return "Вал вращается. Отсчёт начнётся по первому замеру от 400 об/мин."
        case .inProgress, .gap:
            return result.start.rawValue + ". Время прогрева неизвестно. " + caution
        case .noAir:
            return "Без замеров температуры воздуха можно записать прогрев, но условия холодного запуска останутся неподтверждёнными."
        case .noStop, .noRPM, .noCoolant:
            return result.start.rawValue + ". Условия холодного запуска не подтверждены."
        case .warm, .mismatch:
            return result.start.rawValue + ". Повторите после ночной стоянки и сравните начальные температуры с уличным термометром."
        case .ready:
            if !started {
                let single = result.intake == nil || result.ambient == nil
                return (single ? "Доступен один датчик температуры воздуха. " : "") +
                    "Запустите двигатель на стоянке. Отсчёт начнётся по первому замеру от 400 об/мин."
            }
            if result.stopped { return "Показан первый запуск до остановки двигателя. " + caution }
            return caution
        }
    }
}
