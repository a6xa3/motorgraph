import AppKit
import SwiftUI
import UniformTypeIdentifiers

private let accent = Color(red: 0.38, green: 0.87, blue: 0.75)
private let appTitle = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Моторограф"

private extension LibraryModel {
    @discardableResult func chooseLocation(scannerOnly: Bool = false) -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = !scannerOnly
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.prompt = "Открыть"
        panel.message = scannerOnly
            ? "Выберите CSV с каналом Cylinder Mode или Cylinder Deactivation System Command."
            : "Выберите CSV поездки, лог AFM сканера или папку с записями."
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        open(url)
        return true
    }
}

private struct ArchiveView: View {
    @ObservedObject var model: LibraryModel
    let live: LiveSession
    let tools: AdapterPanelModel
    @Binding var showingLive: Bool
    private let locale = Locale(identifier: "ru_RU")
    private func day(_ date: Date) -> String {
        date.formatted(.dateTime.locale(locale).day().month(.wide).year())
    }
    private func time(_ date: Date) -> String {
        date.formatted(.dateTime.locale(locale).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }
    private var sections: [(date: Date, trips: [TripEntry])] {
        let groups = Dictionary(grouping: model.entries) { Calendar.current.startOfDay(for: $0.date) }
        return groups.keys.sorted(by: >).map { ($0, groups[$0] ?? []) }
    }

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.path.ecg").font(.system(size: 24, weight: .medium)).foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(appTitle).font(.system(size: 19, weight: .semibold))
                        Text("OBD-II · Bluetooth").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 17).padding(.top, 16).padding(.bottom, 17)
                Divider()
                Button { model.stopFollowing(); showingLive = true } label: {
                    Label("Сейчас", systemImage: "waveform.path.ecg")
                        .font(.headline).padding(.horizontal, 10).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(showingLive ? accent.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).padding(8)
                Text("Поездки").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 18)
                List(selection: Binding(get: { showingLive ? nil : model.selection }, set: {
                    if let id = $0 { showingLive = false; model.select(id) }
                })) {
                    ForEach(sections, id: \.date) { group in
                        Section(day(group.date)) {
                            ForEach(group.trips) { entry in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(time(entry.date)).font(.system(.body, design: .monospaced).weight(.medium))
                                        if entry.simulated { Text("Симуляция").font(.caption2).foregroundStyle(.orange) }
                                    }
                                    Text(entry.vehicle == .unspecified ? entry.profile : entry.vehicle.title)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .padding(.vertical, 4).tag(entry.id)
                                .help(entry.file.path)
                            }
                        }
                    }
                }.listStyle(.sidebar)
                Divider()
                if let location = model.location, location.standardizedFileURL.path != tools.root.standardizedFileURL.path {
                    Button {
                        showingLive = false
                        model.open(tools.root)
                    } label: {
                        Label("Мои записи", systemImage: "tray.full").frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain).padding(.horizontal, 16).padding(.top, 14)
                }
                Button(action: { if model.chooseLocation() { showingLive = false } }) {
                    Label("Открыть архив…", systemImage: "folder").frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain).padding(16)
            }
            .navigationSplitViewColumnWidth(min: 202, ideal: 235, max: 330)
        } detail: {
            Group {
                if showingLive {
                    LiveDashboardView(session: live, tools: tools, openScannerLog: {
                        if model.chooseLocation(scannerOnly: true) { showingLive = false }
                    }) { folder in
                        showingLive = false
                        model.open(folder.deletingLastPathComponent(), focus: folder.appendingPathComponent("measurements.csv"))
                    }
                } else if let trip = model.trip, let entry = model.selected {
                    let name = [entry.simulated ? "Симуляция" : nil,
                                entry.vehicle == .unspecified ? nil : entry.vehicle.title,
                                day(entry.date), time(entry.date)].compactMap { $0 }.joined(separator: " · ")
                    VStack(alignment: .leading, spacing: 0) {
                        if trip.externalAFM {
                            HStack {
                                Button(model.following ? "Остановить обновление" : "Следить за файлом",
                                       systemImage: model.following ? "pause" : "arrow.triangle.2.circlepath") {
                                    if model.following { model.stopFollowing() } else { model.followScannerLog() }
                                }
                                if let error = model.followError { Text(error).foregroundStyle(.orange).lineLimit(2) }
                            }.font(.callout).padding(.horizontal, 20).padding(.top, 12)
                        }
                        TripChartView(trip: trip, title: trip.externalAFM ? entry.file.lastPathComponent : name,
                                      entry: entry, entries: model.entries, tagVehicle: model.tagSelected).id(entry.file)
                    }
                } else if model.loading {
                    ProgressView("Открываем запись…")
                } else if let message = model.message {
                    ContentUnavailableView {
                        Label("Не удалось открыть запись", systemImage: "exclamationmark.circle")
                    } description: { Text(message) } actions: { Button("Выбрать файл или папку…", action: { model.chooseLocation() }) }
                } else {
                    ContentUnavailableView {
                        Label("Нет поездок", systemImage: "chart.xyaxis.line")
                    } description: {
                        Text("Откройте файл measurements.csv или папку с записями.")
                    } actions: { Button("Выбрать архив…", action: { model.chooseLocation() }) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !showingLive {
                    Button {
                        if let url = model.location { model.open(url) }
                    } label: { Label("Перечитать записи", systemImage: "arrow.clockwise") }
                    .help("Перечитать записи").disabled(model.location == nil).keyboardShortcut("r")
                    Button {
                        if let entry = model.selected { NSWorkspace.shared.activateFileViewerSelecting([entry.file]) }
                    } label: { Label("Показать CSV в Finder", systemImage: "folder") }
                    .help("Показать CSV в Finder").disabled(model.selected == nil)
                }
            }
        }
        .navigationTitle(appTitle)
        .frame(minWidth: 860, minHeight: 600)
        .preferredColorScheme(.dark)
        .tint(accent)
        .onAppear {
            live.onRecordingClosed = { [weak library = model] folder in
                Task { await library?.recordingClosed(in: folder) }
            }
            model.loadInitialLocation(recordingRoot: tools.root)
        }
        .onOpenURL { showingLive = false; model.open($0) }
        .onDisappear { if live.phase.busy { live.stop() }; tools.stop(); model.stopFollowing() }
    }
}

@MainActor
struct MotorgraphApp: App {
    @StateObject private var model = LibraryModel()
    @StateObject private var live = LiveSession()
    @StateObject private var tools = AdapterPanelModel(options: MotorgraphMain.guiOptions)

    var body: some Scene {
        Window(appTitle, id: "archive") {
            ArchiveView(model: model, live: live, tools: tools, showingLive: $model.showingLive)
        }
        .defaultSize(width: 1220, height: 820)
        .commands {
            SidebarCommands()
            CommandGroup(after: .newItem) {
                Button("Открыть CSV или папку…") { if model.chooseLocation() { model.showingLive = false } }.keyboardShortcut("o")
            }
        }
    }
}
