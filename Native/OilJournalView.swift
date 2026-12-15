import SwiftUI

@MainActor
private final class OilJournalModel: ObservableObject {
    let root: URL
    let simulated: Bool
    @Published var selectedVehicle: TripVehicle {
        didSet {
            if selectedVehicle != oldValue { loaded = false }
        }
    }
    @Published var entries: [OilEntry] = []
    @Published var event: OilEvent = .start
    @Published var level: OilLevel = .unknown
    @Published var odometer = ""
    @Published var added = "0"
    @Published var loaded = false
    @Published var saving = false
    @Published var message: String?

    init(root: URL, vehicle: TripVehicle, simulated: Bool) {
        self.root = root
        self.simulated = simulated
        self.selectedVehicle = vehicle
    }

    private var journal: OilJournal? { OilJournal(root: root, vehicle: selectedVehicle, simulated: simulated) }

    func load() async {
        loaded = false
        entries = []
        odometer = ""
        added = "0"
        message = nil
        level = .unknown
        guard let journal else { return }
        do {
            let rows = try await Task.detached { try journal.history() }.value
            guard !Task.isCancelled, self.journal?.file == journal.file else { return }
            entries = rows
            event = rows.isEmpty ? .start : .note
            loaded = true
        } catch {
            if !Task.isCancelled, self.journal?.file == journal.file { message = error.localizedDescription }
        }
    }

    func save() async {
        guard let journal, loaded, !saving else { return }
        let km = odometer, ml = added, kind = event, mark = level
        saving = true
        defer { saving = false }
        do {
            entries = try await Task.detached { try journal.save(odometer: km, added: ml, event: kind, level: mark) }.value
            message = nil
            odometer = ""
            added = "0"
            event = .note
            level = .unknown
        } catch {
            message = error.localizedDescription
        }
    }
}

struct OilJournalView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: OilJournalModel
    private let locale = Locale(identifier: "ru_RU")

    init(root: URL, vehicle: TripVehicle, simulated: Bool) {
        _model = StateObject(wrappedValue: OilJournalModel(root: root, vehicle: vehicle, simulated: simulated))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Журнал масла").font(.title.weight(.semibold))
                if model.simulated { Text("Симуляция").foregroundStyle(.orange) }
                Spacer()
                Picker("Автомобиль", selection: $model.selectedVehicle) {
                    if model.selectedVehicle == .unspecified { Text("Выберите автомобиль").tag(TripVehicle.unspecified) }
                    ForEach([TripVehicle.audiQ3, .escalade], id: \.self) { Text($0.title).tag($0) }
                }.fixedSize().disabled(model.saving)
            }
            if model.selectedVehicle == .unspecified {
                ContentUnavailableView("Выберите автомобиль", systemImage: "car",
                                       description: Text("У Audi и Cadillac отдельные журналы доливок."))
            } else {
                summarySection
                entryForm
                Text("Для сравнения измеряйте уровень на одной отметке, при одинаковом прогреве и выдержке на ровной площадке. После замены масла или пропущенной доливки начните новую серию.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let message = model.message {
                    Text(message).foregroundStyle(.orange).textSelection(.enabled).accessibilityLabel("Ошибка. " + message)
                }
                if !model.entries.isEmpty { historyTable }
                else if model.loaded { Text("В журнале пока нет записей.").foregroundStyle(.secondary) }
                else if model.message == nil { ProgressView() }
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.saving)
            }
        }
        .padding(22)
        .frame(minWidth: 700, idealWidth: 750, minHeight: 470, idealHeight: 590)
        .task(id: model.selectedVehicle) { await model.load() }
    }

    private var summarySection: some View {
        let result = OilSummary(model.entries)
        return HStack(alignment: .top, spacing: 32) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Последний замер").font(.caption).foregroundStyle(.secondary)
                if let row = result.reading {
                    Text("\(row.level.rawValue) · \(row.km) км").font(.headline)
                } else { Text("Нет замера").font(.headline) }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Расход масла").font(.caption).foregroundStyle(.secondary)
                if let last = result.intervals.last {
                    Text("\(rate(last)) л/1000 км за \(last.distanceKM) км").font(.headline.monospacedDigit())
                    if let previous = result.intervals.dropLast().last {
                        Text("Предыдущий интервал · \(rate(previous)) л/1000 км")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else { Text("Нет полного интервала").font(.headline) }
            }
        }
    }

    private func rate(_ interval: OilInterval) -> String {
        interval.litresPer1000KM.formatted(.number.locale(locale).precision(.fractionLength(2)))
    }

    private var entryForm: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text("Событие")
                Picker("Событие", selection: $model.event) {
                    ForEach(OilEvent.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().gridCellColumns(3)
            }
            GridRow {
                Text("Одометр, км")
                TextField("км", text: $model.odometer).accessibilityLabel("Одометр в километрах").frame(width: 108)
                Text("Долито, мл")
                TextField("мл", text: $model.added).accessibilityLabel("Объём доливки в миллилитрах").frame(width: 92)
            }
            GridRow {
                Text("Уровень после")
                Picker("Уровень после", selection: $model.level) {
                    ForEach(OilLevel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().gridCellColumns(2)
                Button("Сохранить") { Task { await model.save() } }
                    .buttonStyle(.borderedProminent).disabled(model.odometer.isEmpty || model.added.isEmpty)
            }
        }.disabled(!model.loaded || model.saving)
    }

    private var historyTable: some View {
        Table(Array(model.entries.reversed())) {
            TableColumn("Время (UTC)") { row in Text(row.recordedUTC ?? "—").monospacedDigit() }.width(min: 140)
            TableColumn("Одометр, км") { row in Text(String(row.km)).monospacedDigit() }.width(min: 78)
            TableColumn("Долито, мл") { row in Text(String(row.ml)).monospacedDigit() }.width(min: 68)
            TableColumn("Событие") { row in Text(row.event.title).help(row.event.title) }
            TableColumn("Уровень") { row in Text(row.level.rawValue).help(row.level.rawValue) }
        }
        .frame(minHeight: 100)
    }
}
