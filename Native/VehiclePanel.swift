import SwiftUI

@MainActor
private final class VehiclePanelModel: ObservableObject {
    let preferences: VehiclePreferences
    @Published var profile: OBDProfile
    @Published var mass: String
    @Published var history: [VehicleEngineCheck]?
    @Published var historyError: String?

    init(vehicle: TripVehicle, current: OBDProfile) {
        let preferences = VehiclePreferences(vehicle: vehicle)
        self.preferences = preferences
        profile = current
        mass = preferences.massKG.map {
            $0.formatted(.number.locale(Locale(identifier: "ru_RU")).grouping(.never).precision(.significantDigits(1...17)))
        } ?? ""
    }

    var validMass: Bool {
        mass.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || VehiclePreferences.parseMass(mass) != nil
    }

    func load(root: URL, vehicle: TripVehicle) async {
        do {
            let checks = try await Task.detached(priority: .utility) {
                try VehicleEngineCheck.history(root: root, vehicle: vehicle)
            }.value
            if !Task.isCancelled { history = checks }
        } catch {
            if !Task.isCancelled { historyError = error.localizedDescription }
        }
    }
}

struct VehiclePanel: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: VehiclePanelModel
    @Binding private var profile: OBDProfile
    private let vehicle: TripVehicle
    private let root: URL

    init(vehicle: TripVehicle, root: URL, profile: Binding<OBDProfile>) {
        self.vehicle = vehicle
        self.root = root
        _profile = profile
        _model = StateObject(wrappedValue: VehiclePanelModel(vehicle: vehicle, current: profile.wrappedValue))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(vehicle == .unspecified ? "Автомобиль без отметки" : vehicle.title, systemImage: "car.side")
                .font(.title2.weight(.semibold))
            GroupBox {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                    GridRow {
                        Text("Профиль опроса")
                        Picker("Профиль опроса", selection: $model.profile) {
                            ForEach(OBDProfile.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.labelsHidden().frame(width: 210)
                    }
                    GridRow {
                        Text("Масса автомобиля")
                        HStack(spacing: 8) {
                            TextField("Не указана", text: $model.mass)
                                .frame(width: 116).accessibilityLabel("Масса в килограммах")
                            Text("кг").foregroundStyle(.secondary)
                            Button("Очистить") { model.mass = "" }.disabled(model.mass.isEmpty)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            Text(model.validMass
                 ? "Для расчёта по разгону укажите фактическую массу с водителем, пассажирами, топливом и багажом. Если масса неизвестна, оставьте поле пустым."
                 : "Введите положительную массу в килограммах. Для дробной части используйте запятую или точку.")
                .font(.callout).foregroundStyle(model.validMass ? Color.secondary : .orange)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Label("История проверок двигателя", systemImage: "stethoscope").font(.headline)
                if vehicle != .unspecified {
                    Text("Только реальные проверки с выбранной меткой автомобиля. Время указано по часам Mac.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            history.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Text("Настройки сохраняются на этом Mac.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    guard model.validMass else { return }
                    model.preferences.massKG = VehiclePreferences.parseMass(model.mass)
                    model.preferences.profile = model.profile
                    profile = model.profile
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!model.validMass)
            }
        }
        .padding(22)
        .frame(minWidth: 740, idealWidth: 800, minHeight: 490, idealHeight: 560)
        .task { await model.load(root: root, vehicle: vehicle) }
    }

    @ViewBuilder private var history: some View {
        if vehicle == .unspecified {
            Text("Проверки без метки могут относиться к разным машинам. Выберите автомобиль для просмотра истории.")
                .foregroundStyle(.secondary)
        } else if let error = model.historyError {
            Text("Не удалось открыть историю. " + error).foregroundStyle(.orange).textSelection(.enabled)
        } else if let checks = model.history {
            if checks.isEmpty {
                Text("В папке записей пока нет проверок для этого автомобиля.").foregroundStyle(.secondary)
            } else {
                Table(checks) {
                    TableColumn("Дата и время") { check in
                        Text(check.started.formatted(date: .numeric, time: .standard)).monospacedDigit()
                    }.width(min: 140)
                    TableColumn("Лампа") { check in
                        Text(check.mil.map { $0 ? "Вкл." : "Выкл." } ?? "Нет данных")
                            .foregroundStyle(check.mil == true ? Color.orange : .secondary)
                    }.width(min: 76)
                    TableColumn("Сохранённые") { codes($0.stored) }
                    TableColumn("Ожидающие") { codes($0.pending) }
                    TableColumn("Постоянные") { codes($0.permanent) }
                    TableColumn("Чтение") { check in
                        Text(check.status.rawValue)
                            .foregroundStyle(check.status == .completed ? Color.secondary : .orange)
                    }.width(min: 86)
                }.frame(minHeight: 128)
            }
        } else { ProgressView() }
    }

    private func codes(_ values: [String]?) -> some View {
        let label = values.map { $0.isEmpty ? "Кодов нет" : $0.joined(separator: ", ") } ?? "Нет данных"
        return Text(label).foregroundStyle(values?.isEmpty == false ? Color.primary : .secondary)
            .help(label).textSelection(.enabled)
    }
}
