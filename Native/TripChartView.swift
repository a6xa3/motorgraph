import SwiftUI

struct TripChartView: View {
    let trip: TripData
    let title: String
    let entry: TripEntry
    let entries: [TripEntry]
    let tagVehicle: (TripVehicle) -> Void
    @StateObject private var state = TripReportState()

    private var reports: [TripReportState.Section] {
        let showThermostat = trip.profile == .thermostat || trip.dashboard.channels.contains(.coolant)
        return TripReportState.Section.allCases.filter { $0 != .thermostat || showThermostat }
    }

    var body: some View {
        ScrollViewReader { reader in
            content(reader)
        }
        .onAppear {
            if trip.profile == .thermostat { state.section = .thermostat }
        }
        .task(id: entry.vehicle) {
            guard !trip.externalAFM else { return }
            state.history = nil
            let worker = Task.detached(priority: .utility) { [trip, entry, entries] in
                try IdleHistory.load(snapshot: trip.dashboard, entry: entry, entries: entries)
            }
            let result = await withTaskCancellationHandler {
                try? await worker.value
            } onCancel: { worker.cancel() }
            if !Task.isCancelled { state.history = result }
        }
    }

    @ViewBuilder private func reportPanel(_ report: TripAnalysis) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let history = state.history, !history.changed.isEmpty && state.section != .history {
                Button {
                    state.section = .history
                } label: {
                    Label("Повторные сдвиги на холостом ходу · \(history.changed.count)   →   Динамика",
                          systemImage: "chart.line.uptrend.xyaxis")
                }.buttonStyle(.plain).foregroundStyle(Color.orange)
            }
            Picker("Отчёт по поездке", selection: $state.section) {
                ForEach(reports, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            switch state.section {
            case .events:
                TripAnalysisPanel(trip: trip, report: report, state: state)
            case .thermostat:
                ThermostatPanel(snapshot: trip.dashboard, vehicle: entry.vehicle, live: false, simulated: entry.simulated) {
                    state.focus = $0
                }
            case .power:
                let kg = trip.recordedMassKG ?? VehiclePreferences(vehicle: entry.vehicle).massKG
                AccelerationPanel(trip: trip, massKG: kg) { state.focus = $0 }
                if trip.recordedMassKG == nil {
                    Text(kg == nil ? "Массу с учётом загрузки можно указать в разделе «Сейчас → Автомобиль»."
                         : "Для этой поездки взята масса из текущих настроек автомобиля.")
                        .font(.caption).foregroundStyle(DashInk.muted)
                }
            case .comparison:
                ComparisonPanel(trip: trip, entry: entry, entries: entries)
            case .history:
                if let history = state.history {
                    IdleHistoryPanel(history: history, entry: entry)
                } else {
                    ProgressView("Сопоставляем поездки…")
                }
            }
        }
    }

    private func content(_ reader: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(title).font(.system(size: 26, weight: .semibold))
                    Spacer(minLength: 4)
                    if !trip.externalAFM && entry.recordedVehicle == .unspecified {
                        Menu("Автомобиль", systemImage: "car") {
                            ForEach(TripVehicle.allCases, id: \.self) { vehicle in
                                Button { tagVehicle(vehicle) } label: {
                                    if entry.vehicle == vehicle { Label(vehicle.title, systemImage: "checkmark") }
                                    else { Text(vehicle.title) }
                                }
                            }
                        }.fixedSize().help("Локальная метка архивной поездки. Файлы останутся без изменений.")
                    }
                }
                HStack(spacing: 10) {
                    Label(trip.externalAFM ? "Данные сканера" : "Архив поездок", systemImage: "clock.arrow.circlepath")
                    Text("·")
                    if trip.externalAFM {
                        Text("\(trip.rowCount) строк")
                    } else {
                        Text("Получено показаний · \(trip.rowCount - trip.quality.invalidReadings) из \(trip.rowCount)")
                    }
                    if trip.reconstructedPower {
                        Text("·")
                        Text("Мощность восстановлена по датчикам")
                    }
                }.font(.subheadline).foregroundStyle(.secondary)
                if let scanner = entry.scannerLabel {
                    Label(scanner, systemImage: "antenna.radiowaves.left.and.right")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                if let fuel = trip.fuel {
                    Label([fuel.per100.map { "\(dashNumber($0, 1)) л/100 км" }, "\(dashNumber(fuel.litres, 2)) л на \(dashNumber(fuel.kilometres, 1)) км",
                           fuel.idleLitres >= 0.005 ? "из них на стоянке \(dashNumber(fuel.idleLitres, 2)) л" : nil]
                        .compactMap { $0 }.joined(separator: "   "), systemImage: "fuelpump")
                        .font(.subheadline).monospacedDigit()
                        .help((fuel.channel == .fuelRate ? "Расход передал ЭБУ." : "Оценка по расходу воздуха и λ. Завышает при торможении двигателем.")
                              + " Учтено \(dashClock(fuel.seconds)) записи с одновременными данными о расходе и скорости.")
                }
                if let error = trip.quality.lastError { readingErrors(trip.quality, last: error) }
                if trip.quality.skippedRows > 0 {
                    Label("Некорректных строк CSV вне статистики · \(trip.quality.skippedRows)",
                          systemImage: "doc.badge.ellipsis").font(.subheadline).foregroundStyle(.orange)
                }
                if let name = trip.afmChannelName {
                    Text(name.lowercased() == "cylinder deactivation system command"
                         ? "Канал сканера · " + name + " · режим, запрошенный ЭБУ"
                         : "Канал сканера · " + name)
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let error = trip.afmError { Text(error).font(.callout).foregroundStyle(.orange) }
                if let info = trip.calibration {
                    CalibrationPanel(calibration: info, simulated: entry.simulated)
                }
                if let report = trip.analysis {
                    reportPanel(report).id("report")
                }
                VStack(alignment: .leading, spacing: 10) {
                    if state.focus != nil {
                        Button("К разбору поездки", systemImage: "arrow.up") {
                            withAnimation { reader.scrollTo("report", anchor: .top) }
                        }.buttonStyle(.plain).foregroundStyle(DashInk.mint)
                    }
                    DashboardCharts(snapshot: trip.dashboard, end: trip.duration, live: false,
                                    profile: state.section == .thermostat ? .thermostat : trip.profile,
                                    afm: trip.afm, afmSimulated: trip.afmSimulated, afmOnly: trip.externalAFM,
                                    focus: state.focus)
                }
                .id("dashboard")
            }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }.background(Color(red: 0.045, green: 0.067, blue: 0.076))
            .onChange(of: state.focus) {
                withAnimation { reader.scrollTo("dashboard", anchor: .top) }
            }
    }

    private func readingErrors(_ quality: TripReadQuality, last: String) -> some View {
        let can = quality.canErrorPackets > 0 ? "    Из них CAN ERROR · \(quality.canErrorPackets)" : ""
        return VStack(alignment: .leading, spacing: 6) {
            Label("Пропущено показаний · \(quality.invalidReadings)    Пакетов с ошибками · \(quality.affectedPackets)\(can)",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .help("Последняя ошибка чтения · " + last)
            if let window = quality.worstTenSeconds, window.packets > 1 {
                HStack(spacing: 12) {
                    Text("Максимум пакетов с ошибками за 10 с · \(window.packets)")
                    Button("На график · \(dashClock(window.start, precise: true))", systemImage: "scope") {
                        state.focus = DashboardFocus(time: window.start, channel: window.channel)
                    }.buttonStyle(.plain).foregroundStyle(DashInk.mint)
                }
            }
        }.font(.subheadline).monospacedDigit()
    }
}
