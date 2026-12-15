import SwiftUI

private final class AccelerationSelection: ObservableObject {
    @Published var index = 0
}

struct AccelerationPanel: View {
    let trip: TripData
    let massKG: Double?
    let select: (DashboardFocus) -> Void
    @StateObject private var selection = AccelerationSelection()

    private let rules = "Минимум 4 растущих показания скорости выше нуля за 3 с или дольше. " +
        "Прирост от 15 км/ч, паузы до 2,5 с. Скачки свыше 36 км/ч за секунду исключены."

    var body: some View {
        if let result = trip.acceleration {
            VStack(alignment: .leading, spacing: 10) {
                if result.runs.isEmpty {
                    heading
                    Text("Подходящих участков нет. " + rules).font(.callout).foregroundStyle(DashInk.muted)
                } else {
                    let index = min(selection.index, result.runs.count - 1)
                    let run = result.runs[index]
                    HStack(spacing: 12) {
                        heading
                        if result.runs.count > 1 {
                            Button("Предыдущий разгон", systemImage: "chevron.left") { selection.index = index - 1 }
                                .labelStyle(.iconOnly).disabled(index == 0)
                            Text("\(index + 1) из \(result.runs.count)").font(.callout.monospacedDigit())
                            Button("Следующий разгон", systemImage: "chevron.right") { selection.index = index + 1 }
                                .labelStyle(.iconOnly).disabled(index == result.runs.count - 1)
                        }
                        Spacer(minLength: 4)
                        Button("На график", systemImage: "scope") {
                            select(DashboardFocus(time: run.focus, channel: .speed))
                        }.help("Показать скорость в середине участка")
                    }.controlSize(.small)
                    comparison(run)
                }
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(DashInk.panel, in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(DashInk.border))
            .foregroundStyle(DashInk.text)
        }
    }

    private var heading: some View {
        HStack(spacing: 8) {
            Image(systemName: "speedometer").foregroundStyle(DashInk.mint)
            Text("Разгон").font(.headline)
        }.help(rules + " Сначала показаны участки с обеими оценками, затем по приросту скорости.")
    }

    @ViewBuilder private func comparison(_ run: AccelerationAnalysis.Run) -> some View {
        let kinetic = run.kineticPS(massKG: massKG)
        let speed = dashNumber(run.startKMH, 0) + " → " + dashNumber(run.endKMH, 0)
        HStack(alignment: .top, spacing: 12) {
            metric("Скорость", speed, "км/ч", dashNumber(run.duration, 2) + " с", DashInk.color(.speed))
            if let kinetic, let massKG {
                metric("На разгон", dashNumber(kinetic, 1), "л.с.",
                       "При массе " + dashNumber(massKG, massKG == massKG.rounded() ? 0 : 1) + " кг", DashInk.text)
            } else {
                metric("На разгон", dashNumber(run.kineticPSPerTonne, 1), "л.с./т", "Масса не задана", DashInk.text)
            }
            metric("По расходу топлива", dashNumber(run.fuelMeanPS, 1), run.fuelMeanPS == nil ? "" : "л.с.",
                   run.fuelMeanPS == nil ? "Неполные данные" : "Среднее по времени", DashInk.mint)
                .help("Среднее по записанной или восстановленной оценке за тот же интервал. " +
                      "Нужны значения на всём участке без ошибок и пауз дольше секунды.")
        }
        Divider().overlay(DashInk.border)
        Text(dashClock(run.start, precise: true) + " – " + dashClock(run.end, precise: true)
             + "    ·    Замеров скорости " + String(run.sampleCount))
            .font(.caption.monospacedDigit()).foregroundStyle(DashInk.muted)
        Text("Для разгона показан средний прирост кинетической энергии за секунду. Уклон дороги, сопротивление движению и потери в трансмиссии не учтены.")
            .font(.callout).foregroundStyle(DashInk.muted)
    }

    private func metric(_ title: String, _ value: String, _ unit: String, _ caption: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout).foregroundStyle(DashInk.muted)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.title3.weight(.semibold)).foregroundStyle(color)
                Text(unit).font(.caption).foregroundStyle(DashInk.muted)
            }
            Text(caption).font(.caption).foregroundStyle(DashInk.muted)
        }
        .lineLimit(1).minimumScaleFactor(0.8).monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
