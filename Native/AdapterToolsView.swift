import AppKit
import SwiftUI

struct AdapterToolsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: AdapterPanelModel
    let vehicle: TripVehicle

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Диагностика").font(.title2.bold())
                    Text(model.simulated ? "Симулятор · " + (vehicle == .unspecified ? TripVehicle.audiQ3.title : vehicle.title)
                                         : model.scanner.label + " · на стоянке")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Button("Check Engine") { model.run(.diagnose, vehicle: vehicle) }
                Button("Блоки OBD") { model.run(.modules, vehicle: vehicle) }
                Button("Все блоки") { model.run(.faults, vehicle: vehicle) }
                    .disabled(vehicle == .unspecified && !model.simulated)
                    .help("Память ошибок кузова, ABS, коробки и других блоков. Только чтение.")
                Button("Сбросить ошибки…") { model.askingToClear = true }
                    .confirmationDialog("Сбросить ошибки?", isPresented: $model.askingToClear) {
                        Button("Сбросить", role: .destructive) { model.run(.clear, vehicle: vehicle, confirmed: true) }
                        Button("Отмена", role: .cancel) {}
                    } message: {
                        Text("Припаркуйтесь, заглушите двигатель и включите зажигание без запуска. Не делайте этого, если двигатель остановила система «старт-стоп». Вместе с кодами сотрутся стоп-кадр и готовность мониторов, может сброситься адаптация смеси. Постоянные коды останутся. Отчёт до сброса сохранится на этом Mac.")
                    }
                if !model.simulated {
                    Button("Поиск Bluetooth") { model.run(.scan, vehicle: vehicle) }
                    if !model.scanner.isClassic {
                        Button("Сервисы GATT") { model.run(.inspect, vehicle: vehicle) }
                    }
                }
            }.disabled(model.busy)
            if model.busy {
                HStack { ProgressView().controlSize(.small); Button("Остановить") { model.stop() } }
            }
            Divider()
            if !model.output.isEmpty {
                ScrollView {
                    Text(model.output).font(.system(.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
            } else {
                Text(vehicle == .escalade
                     ? "«Все блоки» прочитает память ошибок кузова, ABS, коробки и других блоков, температуру масла и давление в шинах. Для идентификации двигателя выберите «Блоки OBD». В отчёте появятся идентификаторы калибровок (CALID) и контрольные суммы (CVN), если ЭБУ поддерживает их чтение."
                     : "Check Engine покажет коды двигателя и доступный стоп-кадр. «Блоки OBD» покажет данные каждого ответившего блока. «Все блоки» прочитает память ошибок коробки, ABS, кузова и других блоков, а также кодировку запирания, зеркал и поворотного света.")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let folder = model.folder {
                Button("Показать отчёт в Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                }
            }
        }.padding(24).frame(minWidth: 660, idealWidth: 720, minHeight: 360, idealHeight: 440)
    }
}
