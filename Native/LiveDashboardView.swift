import SwiftUI

private let telemetryBackground = Color(red: 0.045, green: 0.067, blue: 0.076)

struct LiveDashboardView: View {
    @ObservedObject var session: LiveSession
    @ObservedObject var tools: AdapterPanelModel
    @AppStorage("TripVehicleLabel") private var vehicle: TripVehicle = .unspecified
    let openScannerLog: () -> Void
    let openTrip: (URL) -> Void

    private var stateLabel: String {
        switch session.phase {
        case .idle: return "Отключено"
        case .connecting: return session.simulated ? "Запуск симулятора" : "Подключение"
        case .preparing: return "Проверка ЭБУ"
        case .recording: return "Идёт запись"
        case .stopping: return "Завершение"
        case .finished: return "Запись завершена"
        case .failed: return "Сеанс остановлен"
        }
    }

    private var liveCharts: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let advance = session.phase.busy ? max(0, session.lastPacketEvent.map { HostInstant.now().seconds(since: $0) } ?? 0) : 0
            let pending = session.phase == .idle || (session.folder == nil && !session.phase.busy)
            let afm: AFMTimeline? = pending ? (vehicle == .escalade ? AFMTimeline() : nil) : session.afm
            let end = max(session.elapsed + advance, afm?.events.last?.time ?? 0)
            DashboardCharts(snapshot: session.dashboard, end: end, live: session.phase.busy || session.count == 0,
                            profile: pending ? tools.profile : session.profile,
                            afm: afm, afmSimulated: pending ? tools.simulated : session.simulated,
                            markAFM: session.canMarkAFM ? { session.markAFM($0) } : nil)
                .id(session.folder)
        }
    }

    private var sourcePicker: some View {
        Picker("Источник", selection: $tools.simulated) {
            Text("Автомобиль").tag(false)
            Text("Симулятор").tag(true)
        }.pickerStyle(.segmented).labelsHidden().frame(width: 200)
    }

    private var settings: some View {
        HStack(spacing: 16) {
            Picker("Автомобиль", selection: $vehicle) {
                ForEach(TripVehicle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Профиль", selection: Binding(get: { tools.profile }, set: { chosen in
                tools.profile = chosen
                VehiclePreferences(vehicle: vehicle).profile = chosen
            })) {
                ForEach(OBDProfile.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button("Автомобиль", systemImage: "car") { tools.showingVehicle = true }
                .disabled(session.phase.busy || tools.busy)
            Button("Диагностика", systemImage: "stethoscope") { tools.showingTools = true }
                .disabled(session.phase.busy)
            if vehicle == .escalade {
                Button("Открыть лог AFM…", systemImage: "waveform.path") { openScannerLog() }
            }
            Button("Журнал масла", systemImage: "drop") { tools.showingOil = true }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Телеметрия двигателя").font(.system(size: 28, weight: .semibold))
            HStack(spacing: 6) {
                Circle().fill(session.phase == .recording ? Color.mint : .secondary)
                    .frame(width: 7, height: 7)
                Text(stateLabel)
                if session.phase.busy {
                    Text("·  " + session.scannerLabel).lineLimit(1).truncationMode(.middle)
                } else if tools.simulated {
                    Text("·  Симуляция")
                } else {
                    Text("·  " + tools.scanner.label).lineLimit(1).truncationMode(.middle)
                        .help(tools.scanner.id)
                }
            }.font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var connectionControls: some View {
        HStack(spacing: 12) {
            if session.phase.busy {
                Button("Остановить", systemImage: "stop.fill") { session.stop() }
                    .disabled(session.phase == .stopping)
            } else {
                if !tools.simulated {
                    Button("Сканер", systemImage: "slider.horizontal.3") { tools.showingScanner = true }
                        .disabled(tools.busy)
                        .help("Выбрать другой сканер Bluetooth")
                }
                Button(tools.simulated ? "Начать симуляцию" : "Подключить",
                       systemImage: tools.simulated ? "play.fill" : "antenna.radiowaves.left.and.right") {
                    tools.startRecording(session, vehicle: vehicle)
                }.buttonStyle(.borderedProminent).disabled(tools.busy)
            }
        }.controlSize(.large)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        heading.fixedSize()
                        Spacer(minLength: 0)
                        connectionControls.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        heading
                        connectionControls
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { sourcePicker; settings }.fixedSize()
                    VStack(alignment: .leading, spacing: 10) {
                        sourcePicker
                        settings.labelsHidden()
                    }
                }.disabled(session.phase.busy || tools.busy)
                ViewThatFits(in: .horizontal) {
                    actions.fixedSize()
                    actions.controlSize(.small).labelStyle(.titleOnly)
                }
                if !session.message.isEmpty {
                    Text(session.message).foregroundStyle(session.phase == .failed ? Color.orange : .secondary)
                        .textSelection(.enabled)
                } else if session.phase == .idle && tools.profile != .thermostat {
                    Text(tools.simulated ? "Симулятор сохранит отдельную поездку с пометкой SIM." : "Начните запись на стоянке с включённым зажиганием. CSV и RAW сохраняются автоматически.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !session.phase.busy && tools.profile == .thermostat {
                    Label(tools.simulated
                          ? "Симулятор покажет ускоренный прогрев и сохранит отдельную запись с пометкой SIM."
                          : "После ночной стоянки включите зажигание без запуска двигателя. Нажмите «Подключить» и дождитесь сообщения «Исходные данные записаны».",
                          systemImage: "thermometer.medium")
                        .font(.callout).foregroundStyle(DashInk.mint).fixedSize(horizontal: false, vertical: true)
                }
                if session.count > 0 {
                    if !session.phase.busy {
                        Label("На графиках · \(session.vehicle.title) · \(session.profile.title) · \(session.scannerLabel)",
                              systemImage: "chart.xyaxis.line")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(session.simulated ? Color.orange : .secondary)
                    }
                    HStack(spacing: 14) {
                        if let rate = session.rate {
                            Label("\(rate.formatted(.number.precision(.fractionLength(1)))) изм/с",
                                  systemImage: "waveform.path.ecg")
                                .help("Успешные измерения всех каналов в секунду за последние пять секунд опроса")
                        }
                        Text("\(session.count) измер.")
                        if let ms = session.lastResponseMS {
                            Text("Ответ · \(dashNumber(ms, 0)) мс")
                                .help("От отправки запроса до приёма полного ответа на Mac")
                        }
                        if session.affectedPackets > 0 {
                            Label("Связь · \(session.affectedPackets)", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                                .help("Пакеты с ошибками чтения · \(session.affectedPackets)\nИз них CAN ERROR · \(session.canErrorPackets)")
                        }
                        if !session.phase.busy, let folder = session.folder {
                            Spacer()
                            Button("Открыть запись", systemImage: "chart.xyaxis.line") { openTrip(folder) }
                        }
                    }.font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                }
                if let error = session.afmError {
                    Text("Ошибка журнала AFM. " + error).font(.callout).foregroundStyle(.orange)
                }
                if session.profile == .thermostat && session.count > 0 && session.phase != .preparing {
                    ThermostatPanel(snapshot: session.dashboard, vehicle: session.vehicle,
                                    live: session.phase == .recording, simulated: session.simulated)
                }
                if let info = session.calibration, session.phase != .preparing {
                    CalibrationPanel(calibration: info, simulated: session.simulated)
                }
                liveCharts
            }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }.background(telemetryBackground)
        .onAppear {
            var selection = vehicle
            tools.applyInitial(to: session, vehicle: &selection)
            if selection != vehicle { vehicle = selection }
        }
        .onChange(of: vehicle) { _, selected in
            tools.selectVehicle(selected)
            tools.resetReport()
        }
        .onChange(of: tools.simulated) { _, _ in tools.resetReport() }
        .sheet(isPresented: $tools.showingOil) {
            OilJournalView(root: tools.root, vehicle: vehicle, simulated: tools.simulated)
        }
        .sheet(isPresented: $tools.showingVehicle) {
            VehiclePanel(vehicle: vehicle, root: tools.root, profile: $tools.profile)
        }
        .sheet(isPresented: $tools.showingTools) {
            AdapterToolsView(model: tools, vehicle: vehicle)
        }
        .sheet(isPresented: $tools.showingScanner) {
            ScannerPanel(tools: tools, session: session)
        }
    }
}
