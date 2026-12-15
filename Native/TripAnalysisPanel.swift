import SwiftUI

private extension TripAnalysis.Kind {
    var icon: String {
        switch self {
        case .lamp: return "engine.combustion"
        case .misfires: return "bolt.horizontal.circle"
        case .trims: return "slider.horizontal.3"
        case .lambda: return "waveform.path.ecg"
        case .pressure: return "gauge.with.dots.needle.67percent"
        }
    }

    var rule: String {
        switch self {
        case .lamp: return "Первое чтение с горящей лампой и повторные включения после показания 0. Коды неисправностей читаются отдельно."
        case .misfires: return "Рост счётчика одного цилиндра между чтениями Mode 06. Первое значение служит начальной отметкой. Точное время пропуска неизвестно."
        case .trims: return "STFT или LTFT по модулю от 15 % по одному банку. Минимум три значения одного знака за 10 с или дольше, без пауз более 10 с."
        case .lambda: return "Разница измеренной и заданной λ по модулю от 0,10. Три и более пары одного знака за 0,4 с или дольше. Паузы до 1 с, разброс времени внутри пары до 250 мс. Исключены λ ≤ 0 и λ ≥ 1,99."
        case .pressure: return "Снижение фактического давления минимум на 20 бар и на 20 % за время до 1 с. Из серии спадов с паузами до 1 с показан самый большой. Задание давления неизвестно."
        }
    }
}

private extension TripAnalysis.Event {
    var headline: String {
        switch detail {
        case .lamp: return "При чтении Check Engine включён"
        case .counter(let before, let after):
            return "Цилиндр \(channel.id - 0x06A1) · счётчик \(before) → \(after)  (+\(after - before))"
        case .trim(let percent): return channel.title + " · " + dashNumber(percent, 1) + " %"
        case .mixture(let actual, let target):
            return "λ · факт \(dashNumber(actual, 3))   задание \(dashNumber(target, 3))"
        case .fall(let high, let low):
            return "Рампа · \(dashNumber(high, 1)) → \(dashNumber(low, 1)) \(channel.unit)  (−\(dashNumber(high - low, 1)))"
        }
    }

    func context(_ data: DashboardSnapshot) -> String {
        func reading(_ ch: DashChannel, at time: Double) -> Double? {
            guard let point = data.lastSample(ch, at: time), time - point.time <= 0.25 + 1e-9 else { return nil }
            return point.value
        }
        let period = dashClock(start, precise: true) + " – " + dashClock(end, precise: true)
        switch detail {
        case .lamp: return "Состояние лампы по данным ЭБУ"
        case .counter: return "Между чтениями · " + period
        case .trim: return period + " · показано наибольшее отклонение"
        case .mixture:
            if let air = reading(.maf, at: focus) {
                return period + " · воздух " + dashNumber(air, 1) + " г/с"
            }
            return period
        case .fall:
            let changes = [DashChannel.maf, .rpm].compactMap { ch -> String? in
                guard let first = reading(ch, at: start), let last = reading(ch, at: end) else { return nil }
                let digits = ch == .rpm ? 0 : 1
                return dashNumber(first, digits) + " → " + dashNumber(last, digits) + " " + ch.unit
            }
            return ([dashNumber(end - start, 3) + " с"] + changes).joined(separator: " · ")
        }
    }
}

final class TripReportState: ObservableObject {
    enum Section: String, CaseIterable {
        case events = "Анализ", thermostat = "Термостат", power = "Разгон", comparison = "Сравнение", history = "Динамика"
    }

    @Published var section = Section.events
    @Published var history: IdleHistory?
    @Published var focus: DashboardFocus?
    @Published var expanded = true
    @Published var showTiming = false
    @Published var showRules = false
    @Published var filter: TripAnalysis.Kind?
    @Published var page = 0
}

struct TripAnalysisPanel: View {
    let trip: TripData
    let report: TripAnalysis
    @ObservedObject var state: TripReportState
    private let pageSize = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack { heading; Spacer(); tools }
                VStack(alignment: .leading, spacing: 10) { heading; tools }
            }
            if state.expanded {
                if state.showTiming { intervals } else { eventList }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(DashInk.panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(DashInk.border))
        .foregroundStyle(DashInk.text)
    }

    private var heading: some View {
        Button {
            state.expanded.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: state.expanded ? "chevron.down" : "chevron.right").font(.caption)
                Image(systemName: "waveform.path.ecg").foregroundStyle(DashInk.mint)
                Text("Разбор поездки").font(.headline)
            }
        }.buttonStyle(.plain)
    }

    private var tools: some View {
        HStack(spacing: 10) {
            Picker("Отчёт", selection: $state.showTiming) {
                Text("События · \(report.events.count)").tag(false)
                Text("Интервалы").tag(true)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 235)
                .onChange(of: state.showTiming) { state.expanded = true }
            Button("Правила отбора", systemImage: "info.circle") { state.showRules = true }
                .labelStyle(.iconOnly).buttonStyle(.plain).help("Правила отбора и доступные данные")
                .popover(isPresented: $state.showRules) { rules }
        }
    }

    private var rules: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Как отбираются события").font(.headline)
            Text("Пороги помогают найти фрагменты для просмотра. Заводские допуски и причину неисправности по ним определить нельзя.")
                .foregroundStyle(.secondary)
            ForEach(TripAnalysis.Kind.allCases, id: \.self) { kind in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Label(kind.rawValue, systemImage: kind.icon).fontWeight(.medium)
                        Spacer()
                        Text(report.assessed.contains(kind) ? "Событий · \(report.counts[kind, default: 0])" : "Недостаточно данных")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(kind.rule).font(.callout).foregroundStyle(.secondary)
                }
            }
            Text("Сопоставлено пар λ · \(report.lambdaPairs)").font(.caption.monospacedDigit())
        }.padding(18).frame(width: 435).fixedSize(horizontal: false, vertical: true)
    }

    private func chip(_ kind: TripAnalysis.Kind?) -> some View {
        let count = kind.map { report.assessed.contains($0) ? String(report.counts[$0, default: 0]) : "—" }
        let active = state.filter == kind
        return Button {
            state.filter = kind
            state.page = 0
        } label: {
            HStack(spacing: 5) {
                Text(kind?.rawValue ?? "Все")
                if let count { Text(count).monospacedDigit().foregroundStyle(active ? DashInk.mint : DashInk.muted) }
            }.font(.callout.weight(.medium)).fixedSize().padding(.horizontal, 8).padding(.vertical, 5)
                .background(active ? DashInk.mint.opacity(0.13) : Color.white.opacity(0.04), in: Capsule())
        }.buttonStyle(.plain).help(kind?.rule ?? "Все события по времени")
    }

    @ViewBuilder private var eventList: some View {
        let filter = state.filter
        let page = state.page
        let rows = filter.map { kind in report.events.filter { $0.kind == kind } } ?? report.events
        let offset = page * pageSize
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip(nil)
                ForEach(TripAnalysis.Kind.allCases, id: \.self) { chip($0) }
            }
        }
        if let filter {
            Text(filter.rule).font(.callout).foregroundStyle(DashInk.muted)
            if filter == .misfires && !report.initialCounts.isEmpty {
                let values = report.initialCounts.sorted { $0.key < $1.key }.map { "Ц\($0.key) · \($0.value)" }
                Text("При первом чтении    " + values.joined(separator: "    ")).font(.callout.monospacedDigit())
            }
        } else {
            Text("Выберите событие, чтобы перейти к графику. Для рампы доступно только фактическое давление.")
                .font(.callout).foregroundStyle(DashInk.muted)
        }
        if rows.isEmpty {
            let available = filter.map(report.assessed.contains) ?? !report.assessed.isEmpty
            Text(available ? "По доступным данным совпадений с фильтром нет." : "Недостаточно данных для проверки.")
                .font(.callout).foregroundStyle(DashInk.muted)
        } else {
            VStack(spacing: 0) {
                ForEach(rows.indices.dropFirst(offset).prefix(pageSize), id: \.self) { index in
                    Divider().overlay(DashInk.border)
                    eventRow(rows[index])
                }
            }
            if rows.count > pageSize {
                HStack(spacing: 8) {
                    Text("\(offset + 1)–\(min(offset + pageSize, rows.count)) из \(rows.count)")
                        .monospacedDigit().foregroundStyle(DashInk.muted)
                    Spacer()
                    Button("Назад") { state.page -= 1 }.disabled(page == 0)
                    Button("Дальше") { state.page += 1 }.disabled(offset + pageSize >= rows.count)
                }.controlSize(.small)
            }
        }
    }

    private func eventRow(_ event: TripAnalysis.Event) -> some View {
        Button {
            state.focus = DashboardFocus(time: event.focus, channel: event.channel)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: event.kind.icon).frame(width: 21).foregroundStyle(DashInk.color(event.channel))
                Text(dashClock(event.focus, precise: true)).font(.callout.monospacedDigit()).foregroundStyle(DashInk.mint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(event.headline).fontWeight(.medium)
                    Text(event.context(trip.dashboard)).font(.caption).foregroundStyle(DashInk.muted)
                }.monospacedDigit()
                Spacer(minLength: 0)
                Image(systemName: "scope").foregroundStyle(DashInk.muted)
            }.padding(.vertical, 9).contentShape(Rectangle())
        }.buttonStyle(.plain).help("Показать на графике · " + event.channel.title)
    }

    @ViewBuilder private var intervals: some View {
        if let median = trip.quality.medianResponseMS, let p95 = trip.quality.p95ResponseMS {
            Text("Запрос → ответ · медиана \(dashNumber(median, 1)) мс · 95-й процентиль \(dashNumber(p95, 1)) мс")
                .font(.callout.monospacedDigit())
        }
        Text("Интервалы между успешными замерами в секундах. Нажмите на канал, чтобы увидеть конец самой длинной паузы.")
            .font(.callout).foregroundStyle(DashInk.muted)
        ScrollView {
            Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 9) {
                GridRow {
                    Text("Канал").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Замеры")
                    Text("Ошибки")
                    Text("Гц").help("Средняя частота успешных измерений между первым и последним замерами")
                    Text("Медиана")
                    Text("95 %").help("95 % интервалов не превышают это значение")
                    Text("Макс.")
                }.font(.caption.weight(.medium)).foregroundStyle(DashInk.muted)
                ForEach(trip.cadence, id: \.channel) { item in
                    GridRow {
                        Button {
                            if let end = item.gapEnd { state.focus = DashboardFocus(time: end, channel: item.channel) }
                        } label: {
                            Text(item.channel.title).foregroundStyle(item.gapEnd == nil ? DashInk.muted : DashInk.mint)
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(item.gapEnd == nil)
                        Text("\(item.validCount)")
                        Text("\(item.invalidCount)").foregroundStyle(item.invalidCount == 0 ? DashInk.muted : Color.orange)
                        Text(dashNumber(item.frequencyHz, 2))
                        Text(dashNumber(item.medianInterval, 3))
                        Text(dashNumber(item.p95Interval, 3))
                        Text(dashNumber(item.longestInterval, 3))
                    }
                }
            }.font(.callout.monospacedDigit()).padding(.trailing, 10)
        }.frame(height: min(270, CGFloat(trip.cadence.count + 1) * 32))
    }
}
