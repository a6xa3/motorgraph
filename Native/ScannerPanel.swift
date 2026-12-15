import SwiftUI

@MainActor
final class ScannerBrowser: ObservableObject {
    @Published var showAll = false
    @Published private(set) var devices: [BLEAdvertisement] = []
    @Published private(set) var paired: [ScannerChoice] = []
    @Published private(set) var status = ""
    @Published private(set) var error = ""
    private var task: Task<Void, Never>?

    var busy: Bool { !status.isEmpty }

    func scan(seconds: Double) {
        guard !busy else { return }
        devices = []
        error = ""
        status = "Ищем устройства поблизости…"
        paired = ClassicTransport.pairedScanners()
        task = Task {
            let radio = BLETransport(scanSeconds: seconds, purpose: .scan)
            defer { radio.close(); status = ""; task = nil }
            do {
                try await radio.connect()
                try Task.checkCancellation()
                devices = radio.discovery.devices.values.sorted(by: BLEAdvertisement.ordered)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func choose(_ scanner: ScannerChoice, seconds: Double, save: @escaping (ScannerChoice) -> Void) {
        guard !busy else { return }
        guard let id = scanner.bleID else { save(scanner); return }
        error = ""
        status = "Проверяем сервисы GATT…"
        task = Task {
            let radio = BLETransport(device: id, scanSeconds: seconds, purpose: .validate)
            defer { radio.close(); status = ""; task = nil }
            do {
                try await radio.connect()
                try Task.checkCancellation()
                guard let info = radio.scannerInfo, radio.deviceIdentifier == id else {
                    throw OBDIssue("Не удалось подтвердить выбранный сканер.")
                }
                save(.ble(id: id, name: info.name))
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func cancel() { task?.cancel() }
}

struct ScannerPanel: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var tools: AdapterPanelModel
    let session: LiveSession
    @StateObject private var browser = ScannerBrowser()

    var body: some View {
        ScannerList(current: tools.scanner, devices: browser.devices, paired: browser.paired,
                    showAll: $browser.showAll, status: browser.status, error: browser.error,
                    refresh: { browser.scan(seconds: tools.scanSeconds) },
                    cancel: { browser.cancel(); dismiss() }) { choice in
            browser.choose(choice, seconds: tools.scanSeconds) { confirmed in
                tools.selectScanner(confirmed, session: session)
                dismiss()
            }
        }
        .onAppear { browser.scan(seconds: tools.scanSeconds) }
        .onDisappear { browser.cancel() }
    }
}

struct ScannerList: View {
    let current: ScannerChoice
    let devices: [BLEAdvertisement]
    let paired: [ScannerChoice]
    @Binding var showAll: Bool
    let status: String
    let error: String
    let refresh: () -> Void
    let cancel: () -> Void
    let choose: (ScannerChoice) -> Void

    private var visible: [BLEAdvertisement] {
        devices.filter { showAll || $0.isCandidate || $0.id == current.bleID }
    }

    private func row(_ choice: ScannerChoice, signal: String, enabled: Bool = true) -> some View {
        HStack(spacing: 12) {
            Image(systemName: choice.isClassic ? "cable.connector" : "antenna.radiowaves.left.and.right")
                .font(.title3).foregroundStyle(Color.mint)
                .frame(width: 34, height: 34).background(.mint.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(choice.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(signal).font(.caption).foregroundStyle(.secondary).fixedSize()
                }
                Text(choice.id).font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer(minLength: 4)
            if choice.id == current.id {
                Label("Выбран", systemImage: "checkmark.circle.fill").foregroundStyle(Color.mint)
            } else {
                Button("Выбрать") { choose(choice) }.disabled(!enabled || !status.isEmpty)
            }
        }.padding(12)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Сканер Bluetooth").font(.title2.bold())
                    Text("Сейчас выбран · " + current.label).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("Закрыть", action: cancel).keyboardShortcut(.cancelAction)
            }
            HStack {
                Button("Обновить", systemImage: "arrow.clockwise", action: refresh).disabled(!status.isEmpty)
                if !status.isEmpty {
                    ProgressView().controlSize(.small)
                    Text(status).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Toggle("Все устройства BLE", isOn: $showAll).toggleStyle(.switch).controlSize(.small)
            }
            if !error.isEmpty { Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled) }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Bluetooth LE").font(.headline).foregroundStyle(.secondary)
                    if visible.isEmpty && status.isEmpty {
                        Text(devices.isEmpty ? "Устройств поблизости не найдено."
                             : "Знакомых названий нет. Включите «Все устройства BLE», если ваш сканер называется иначе.")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                    ForEach(visible) { device in
                        row(device.choice, signal: device.signal, enabled: device.connectable || device.connected)
                    }
                    Text("Bluetooth Classic · SPP").font(.headline).foregroundStyle(.secondary).padding(.top, 10)
                    ForEach(paired) { choice in row(choice, signal: "Сопряжён с Mac") }
                    if paired.isEmpty {
                        Text("Для сканера с последовательным портом сначала создайте пару в настройках Bluetooth на Mac.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Text("Выбирайте только свой OBD-II сканер с ELM327. Выбор запомнится на этом Mac. Опрос начнётся после нажатия «Подключить».")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if current != .automatic {
                Button("Вернуть автопоиск BROM S10") { choose(.automatic) }.disabled(!status.isEmpty)
            }
        }.padding(22).frame(width: 600, height: 496)
    }
}
