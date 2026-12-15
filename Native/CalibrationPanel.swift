import SwiftUI

/// Keep the two arrays independent. A controller can report different counts.
struct CalibrationPanel: View {
    let calibration: EngineCalibration
    let simulated: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Label("Калибровка двигателя", systemImage: "cpu")
                    .font(.subheadline.weight(.semibold))
                Text("Mode 09 · \(calibration.requestAddress) → 7E8")
                    .font(.caption.monospaced()).foregroundStyle(DashInk.muted)
                if simulated { Text("Симуляция").font(.caption).foregroundStyle(.orange) }
            }
            if calibration.mask == nil {
                Text("CALID и CVN недоступны · " + (calibration.errors["0900"] ?? "нет ответа на запрос поддержки"))
                    .font(.callout).foregroundStyle(DashInk.muted)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    field("CALID", calibration.calids, command: "0904")
                    field("CVN", calibration.cvns, command: "0906")
                }
            }
        }
        .foregroundStyle(DashInk.text).textSelection(.enabled)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
        .help("CALID — идентификаторы текущих калибровок. CVN — их контрольные числа. Для проверки нужны эталонные данные производителя для этого автомобиля. История перепрошивок здесь недоступна.")
    }

    private func field(_ label: String, _ values: [String], command: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(DashInk.muted)
            if values.isEmpty {
                Text(calibration.errors[command] ?? "нет данных")
                    .font(.callout).foregroundStyle(DashInk.muted)
            } else {
                Text(values.joined(separator: "  ·  ")).font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
