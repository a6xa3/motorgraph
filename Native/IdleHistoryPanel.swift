import SwiftUI

struct IdleHistoryPanel: View {
    let history: IdleHistory
    let entry: TripEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Прогретый двигатель · холостой ход", systemImage: "chart.line.uptrend.xyaxis")
                .font(.headline)
            Text("Сравниваем медианы при 0 км/ч, 550–1100 об/мин и температуре охлаждающей жидкости от 80 °C. Длительность участка от 10 с.")
                .font(.callout).foregroundStyle(DashInk.muted)
            if entry.simulated {
                Text("Симуляции исключены из истории автомобиля.")
            } else if entry.vehicle == .unspecified {
                Text("Укажите автомобиль вверху этой поездки и в прежних записях, чтобы связать их на этом Mac.")
            } else if history.compared > 0 {
                Text("Сопоставлено прежних поездок · \(history.compared)").foregroundStyle(DashInk.mint)
            } else if !history.rows.isEmpty {
                Text("В открытом архиве пока нет сопоставимых поездок этого автомобиля.")
            }
            if history.rows.isEmpty {
                Text("В этой записи недостаточно данных о прогретом холостом ходе.").foregroundStyle(DashInk.muted)
            } else {
                Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 9) {
                    GridRow {
                        Text("Канал").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Поездка")
                        Text("Ранее")
                        Text("Разница")
                        Text("Записей")
                    }.font(.caption.weight(.medium)).foregroundStyle(DashInk.muted)
                    ForEach(history.rows, id: \.channel) { row in
                        let ch = row.channel
                        GridRow {
                            HStack(spacing: 5) {
                                if row.repeatedShift { Image(systemName: "arrow.up.arrow.down").foregroundStyle(.orange) }
                                Text(ch.title + ", " + ch.unit)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Text(dashNumber(row.current, ch.decimals))
                            Text(dashNumber(row.typical, ch.decimals))
                            Text(dashNumber(row.typical.map { row.current - $0 }, ch.decimals))
                                .foregroundStyle(row.repeatedShift ? Color.orange : DashInk.muted)
                            Text("\(row.previous.count)")
                        }.help("Прежние медианы от новых к старым · " + row.previous.map {
                            dashNumber($0, ch.decimals)
                        }.joined(separator: "  ·  "))
                    }
                }.font(.callout.monospacedDigit())
                Text("«Ранее» показывает медиану по предыдущим поездкам, до шести включительно. Для коррекций разница дана в процентных пунктах. Цветом выделены сдвиги в двух последних записях относительно как минимум трёх предыдущих.")
                    .font(.caption).foregroundStyle(DashInk.muted)
            }
            if history.unreadable > 0 {
                Text("Не удалось открыть записей · \(history.unreadable)").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(DashInk.panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(DashInk.border))
    }
}
