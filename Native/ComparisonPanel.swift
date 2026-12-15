import SwiftUI

private extension TripEntry {
    var comparisonName: String {
        let name = file.lastPathComponent == "measurements.csv"
            ? file.deletingLastPathComponent().lastPathComponent : file.lastPathComponent
        return date.formatted(date: .numeric, time: .standard) + " · " + name
    }
}

private final class ComparisonSelection: ObservableObject {
    @Published var entry: TripEntry?
    @Published var other: TripData?
    @Published var error: String?
}

struct ComparisonPanel: View {
    let trip: TripData
    let entry: TripEntry
    let entries: [TripEntry]
    @StateObject private var selection = ComparisonSelection()

    var body: some View {
        let choices = TripComparison.candidates(entries, excluding: entry, simulated: trip.afmSimulated || entry.simulated)
        VStack(alignment: .leading, spacing: 10) {
            if choices.isEmpty {
                Text("Для сравнения откройте папку с двумя поездками. Симуляции и реальные поездки сравниваются отдельно.")
                    .foregroundStyle(DashInk.muted)
            } else {
                Menu {
                    ForEach(choices) { item in
                        Button(item.comparisonName + " · " + item.vehicle.title) {
                            guard selection.entry?.id != item.id || selection.error != nil else { return }
                            selection.other = nil
                            selection.error = nil
                            selection.entry = item
                        }
                    }
                } label: {
                    Label(selection.entry?.comparisonName ?? "Выбрать вторую поездку", systemImage: "chart.xyaxis.line")
                        .lineLimit(1)
                }
                if let error = selection.error {
                    Text(error).foregroundStyle(.orange)
                } else if let selected = selection.entry, let other = selection.other {
                    let channels = TripComparison.common(trip, other)
                    if channels.isEmpty {
                        Text("Нет общих каналов с совместимыми единицами и успешными замерами.")
                    } else {
                        if entry.vehicle == .unspecified || selected.vehicle == .unspecified || selected.vehicle != entry.vehicle {
                            Label("Автомобили · А — \(entry.vehicle.title), Б — \(selected.vehicle.title)",
                                  systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
                        }
                        ComparisonChart(a: trip, b: other, entryA: entry, entryB: selected, channels: channels)
                            .id(selected.file)
                    }
                } else if selection.entry != nil {
                    ProgressView("Читаю вторую поездку…").controlSize(.small)
                }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(DashInk.panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(DashInk.border))
        .foregroundStyle(DashInk.text)
        .task(id: selection.entry?.id) {
            guard let target = selection.entry, selection.other == nil else { return }
            do {
                let source = entry.file
                let other = try await Task.detached(priority: .userInitiated) {
                    try TripComparison.load(target, excluding: source)
                }.value
                guard !Task.isCancelled else { return }
                guard other.afmSimulated == trip.afmSimulated else {
                    selection.error = "Нельзя сравнить симуляцию с реальной поездкой."
                    selection.entry = nil
                    return
                }
                selection.other = other
            } catch {
                guard !Task.isCancelled else { return }
                selection.error = error.localizedDescription
                selection.entry = nil
            }
        }
    }
}

private final class ComparisonControls: ObservableObject {
    @Published var channel: DashChannel?
    @Published var graph: TripComparison?
    @Published var offset = 0.0
    @Published var cursor: Double?
}

private let colorB = DashInk.color(.rail)

private struct ComparisonChart: View {
    let a: TripData
    let b: TripData
    let entryA: TripEntry
    let entryB: TripEntry
    let channels: [DashChannel]
    @StateObject private var controls = ComparisonControls()

    var body: some View {
        let channel = controls.channel ?? channels[0]
        VStack(alignment: .leading, spacing: 10) {
            Picker("Параметр", selection: Binding(get: { channel }, set: { controls.channel = $0 })) {
                ForEach(channels) { item in Text(item.title).tag(item) }
            }
            if let graph = controls.graph, graph.channel == channel {
                plot(graph)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: [channel.id, a.dashboard.revision]) {
            let first = a.dashboard.series[channel] ?? [], second = b.dashboard.series[channel] ?? []
            let graph = await Task.detached(priority: .userInitiated) {
                TripComparison(first, second, channel: channel)
            }.value
            if !Task.isCancelled { controls.graph = graph }
        }
    }

    private func plot(_ graph: TripComparison) -> some View {
        let shift = controls.offset
        let overlap = graph.overlap(offset: shift)
        let axis = DashWindow(start: min(0, shift), end: max(a.duration, b.duration + shift))
        let time = max(axis.start, min(axis.end, controls.cursor ?? overlap?.lowerBound ?? 0))
        let limits = -max(1, ceil(b.duration))...max(1, ceil(a.duration))
        let adjustment = Binding(get: { controls.offset }, set: { value in
            if value.isFinite {
                controls.offset = (min(limits.upperBound, max(limits.lowerBound, value)) * 10).rounded() / 10
            }
        })
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                legend(entryA, a, graph.channel, time, second: false)
                legend(entryB, b, graph.channel, time - shift, second: true)
            }
            GeometryReader { proxy in
                let width = max(1, proxy.size.width - 68)
                ZStack(alignment: .topLeading) {
                    ComparisonLines(graph: graph, shift: shift, axis: axis).equatable()
                    Rectangle().fill(.white.opacity(0.7)).frame(width: 1, height: proxy.size.height - 32)
                        .offset(x: 58 + axis.fraction(time) * width, y: 8)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged {
                    controls.cursor = axis.time(at: ($0.location.x - 58) / width)
                })
            }.frame(height: 180)
            HStack {
                Text("Курсор А · " + signedClock(time))
                Slider(value: Binding(get: { time }, set: { controls.cursor = $0 }),
                       in: axis.start...max(axis.start + 0.001, axis.end)).tint(DashInk.mint)
                    .disabled(axis.end == axis.start).accessibilityLabel("Общий курсор поездок")
                Text("Б · " + signedClock(time - shift))
            }.font(.caption.monospacedDigit())
            HStack {
                Text("Сдвиг Б, с")
                Slider(value: adjustment, in: limits).tint(colorB).accessibilityLabel("Сдвиг второй поездки")
                TextField("Секунды", value: adjustment, format: .number.precision(.fractionLength(1)))
                    .frame(width: 72).monospacedDigit()
                Stepper("Сдвиг на 0,1 с", value: adjustment, in: limits, step: 0.1).labelsHidden()
                Button("С начала") { controls.offset = 0; controls.cursor = nil }
            }.controlSize(.small)
            if overlap == nil {
                Text("Интервалы измерений не пересекаются. Измените сдвиг Б.").foregroundStyle(.orange)
            } else {
                Text("Положительный сдвиг перемещает Б вправо. Под значением указано время замера в своей поездке.")
                    .foregroundStyle(DashInk.muted)
            }
        }.font(.caption)
    }

    private func legend(_ entry: TripEntry, _ trip: TripData, _ channel: DashChannel, _ time: Double,
                        second: Bool) -> some View {
        let point = TripComparison.reading(trip, channel, at: time)
        return VStack(alignment: .leading, spacing: 4) {
            Text((second ? "Б  ┄  " : "А  ━  ") + entry.comparisonName).lineLimit(1).help(entry.file.path)
            Text(dashNumber(point?.value, channel.decimals) + " " + channel.unit)
                .font(.title3.weight(.semibold))
            Text(point.map { "Замер · " + dashClock($0.time, precise: true) } ?? "Нет замера у курсора")
                .foregroundStyle(DashInk.muted)
        }
        .monospacedDigit().foregroundStyle(second ? colorB : DashInk.mint)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func signedClock(_ seconds: Double) -> String {
        (seconds < 0 ? "−" : "") + dashClock(abs(seconds), precise: true)
    }
}

// Moving the cursor only updates the marker and legends, never the two paths.
private struct ComparisonLines: View, Equatable {
    let graph: TripComparison
    let shift: Double
    let axis: DashWindow
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.graph.id == rhs.graph.id && lhs.shift == rhs.shift && lhs.axis == rhs.axis
    }

    var body: some View {
        Canvas { context, size in
            let box = CGRect(x: 58, y: 8, width: max(1, size.width - 68), height: size.height - 32)
            func y(_ value: Double) -> CGFloat {
                let delta = graph.high / 2 - graph.low / 2
                return box.maxY - box.height * (delta > 0 ? (value / 2 - graph.low / 2) / delta : 0.5)
            }
            func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ anchor: UnitPoint) {
                context.draw(Text(text).font(.caption2.monospacedDigit()).foregroundStyle(DashInk.muted),
                             at: CGPoint(x: x, y: y), anchor: anchor)
            }
            let mid = graph.low / 2 + graph.high / 2
            for value in graph.low == graph.high ? [mid] : [graph.low, mid, graph.high] {
                let level = y(value)
                var path = Path()
                path.move(to: CGPoint(x: box.minX, y: level))
                path.addLine(to: CGPoint(x: box.maxX, y: level))
                context.stroke(path, with: .color(DashInk.grid), lineWidth: 1)
                label(dashNumber(value, graph.channel.decimals), box.minX - 6, level, .trailing)
            }
            for i in 0...2 {
                let t = axis.time(at: CGFloat(i) / 2)
                let stamp = (t < 0 ? "−" : "") + dashClock(abs(t), precise: axis.span < 5)
                label(stamp, box.minX + CGFloat(i) / 2 * box.width, box.maxY + 6,
                      i == 0 ? .topLeading : (i == 1 ? .top : .topTrailing))
            }
            func line(_ trace: TripComparison.Trace, shifted: Bool) {
                var path = Path(), dots = Path(), run = -1
                for p in trace.points {
                    let x = box.minX + box.width * axis.fraction(p.time + (shifted ? shift : 0))
                    let point = CGPoint(x: x, y: y(p.value))
                    if run == p.run { path.addLine(to: point) }
                    else {
                        path.move(to: point)
                        dots.addEllipse(in: CGRect(x: x - 1.6, y: point.y - 1.6, width: 3.2, height: 3.2))
                        run = p.run
                    }
                }
                let ink = GraphicsContext.Shading.color(shifted ? colorB : DashInk.mint)
                context.stroke(path, with: ink, style: StrokeStyle(lineWidth: 1.7, lineJoin: .round, dash: shifted ? [5, 3] : []))
                context.fill(dots, with: ink)
            }
            line(graph.a, shifted: false)
            line(graph.b, shifted: true)
        }.accessibilityHidden(true)
    }
}
