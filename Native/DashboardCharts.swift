import SwiftUI

enum DashInk {
    static let panel = Color(red: 0.082, green: 0.104, blue: 0.123)
    static let border = Color.white.opacity(0.12)
    static let grid = Color.white.opacity(0.095)
    static let text = Color(red: 0.94, green: 0.96, blue: 0.97)
    static let muted = Color(red: 0.67, green: 0.72, blue: 0.75)
    static let mint = Color(red: 0.44, green: 0.88, blue: 0.75)
    static func color(_ channel: DashChannel) -> Color {
        switch channel.id {
        case -1, -3: return mint
        case 0x05: return mint
        case 0x0C: return Color(red: 0.74, green: 0.66, blue: 0.98)
        case 0x23, 0x44, 0x06, 0x5E, 0x14, 0x15, 0x3C, 0x61: return Color(red: 1.00, green: 0.73, blue: 0.47)
        case 0x34, 0x24, 0x10: return Color(red: 0.40, green: 0.81, blue: 0.99)
        case 0x07, -2: return Color(red: 0.68, green: 0.85, blue: 0.51)
        case 0x08, 0x09, 0x18, 0x19, 0x3D, 0x62: return Color(red: 0.45, green: 0.78, blue: 0.99)
        default: return Color(red: 0.60, green: 0.78, blue: 0.87)
        }
    }
}

func dashNumber(_ value: Double?, _ digits: Int) -> String {
    guard let value, value.isFinite else { return "—" }
    let result = abs(value) >= 1e8 ? String(format: "%.2e", value) : String(format: "%.*f", digits, value)
    return result.replacingOccurrences(of: ".", with: ",")
}

private func fullDecimal(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "—" }
    let parts = String(value).split(separator: "e")
    guard parts.count == 2, let exponent = Int(parts[1]) else {
        return String(value).replacingOccurrences(of: ".", with: ",")
    }
    let mantissa = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "-+")).split(separator: ".")
    let digits = mantissa.joined()
    let position = mantissa[0].count + exponent
    let sign = value < 0 ? "−" : ""
    if position <= 0 { return sign + "0," + String(repeating: "0", count: -position) + digits }
    if position >= digits.count { return sign + digits + String(repeating: "0", count: position - digits.count) }
    return sign + digits.prefix(position) + "," + digits.dropFirst(position)
}

func dashClock(_ value: Double, precise: Bool = false) -> String {
    let seconds = max(0, value)
    let whole = Int(seconds.rounded(.down))
    let milliseconds = Int(((seconds - Double(whole)) * 1000).rounded())
    let total = whole + (precise ? milliseconds / 1000 : 0)
    let time = total >= 3600 ? "\(total / 3600)" + String(format: ":%02d:%02d", total / 60 % 60, total % 60)
        : String(format: "%d:%02d", total / 60, total % 60)
    return precise ? time + String(format: ",%03d", milliseconds % 1000) : time
}

struct DashboardFocus: Equatable {
    let time: Double
    let channel: DashChannel
    // Two clicks on the same event must both bring the cursor back.
    let id = UUID()

    init(time: Double, channel: DashChannel) {
        self.time = time
        self.channel = channel
    }
}

final class DashCursor: ObservableObject {
    @Published var time: Double?
    @Published var windowEnd: Double?
    @Published var selected: [DashChannel]?
    @Published var tableOnly = false
    @Published var detail: DashWindow?

    func window(latest: Double, live: Bool) -> DashWindow {
        guard live else { return detail ?? DashWindow(start: 0, end: latest) }
        let last = min(latest, windowEnd ?? latest)
        return DashWindow(start: max(0, last - 60), end: last)
    }

    func focus(_ event: DashboardFocus?, latest: Double, live: Bool, shown: [DashChannel]) {
        guard !live, let event, event.time.isFinite else { return }
        selected = [event.channel] + shown.filter { $0 != event.channel }
        tableOnly = false
        let t = min(latest, max(0, event.time))
        time = t
        detail = DashWindow.detail(around: t, latest: latest)
    }

    func pin(_ value: Double, latest: Double, live: Bool) {
        let t = min(latest, max(0, value))
        if live {
            let visible = window(latest: latest, live: true)
            if !visible.contains(t) {
                windowEnd = min(latest, max(60, t + 30))
            } else if windowEnd == nil {
                windowEnd = visible.end
            }
        } else if let detail, !detail.contains(t) {
            // A jump via the overview slider, AFM timeline or peak button.
            self.detail = DashWindow.detail(around: t, latest: latest)
        }
        time = t
    }

    func toggleDetail(latest: Double) {
        detail = detail == nil ? DashWindow.detail(around: time ?? latest, latest: latest) : nil
    }

    func reset() {
        windowEnd = nil
        detail = nil
        time = nil
    }
}

private struct DashReading {
    let sample: Sample?
    let status: String
    let caution: Bool
    let current: Bool

    init(_ channel: DashChannel, snapshot: DashboardSnapshot, at time: Double, live: Bool) {
        let last = snapshot.lastSample(channel, at: time)
        sample = snapshot.lastValid(channel, at: time)
        let age = sample.map { max(0, time - $0.time) }
        let ageText = age.map { $0 < 60 ? "\(dashNumber($0, $0 < 10 ? 1 : 0)) с" : dashClock($0) }
        if last == nil {
            current = false
            caution = false
            if snapshot.supported(channel) == false {
                status = "ЭБУ не поддерживает"
            } else {
                status = snapshot.series[channel] == nil
                    ? (live ? "Нет данных канала" : "Канал не записан") : "До курсора данных нет"
            }
        } else if last?.value == nil {
            current = false
            caution = true
            let reason = channel.id < 0 ? "Нет оценки" : "Ошибка чтения"
            status = ageText.map { "\(reason) · последнее \($0) назад" } ?? reason
        } else if channel.isSessionConstant {
            current = true
            caution = false
            status = "Параметр сеанса"
        } else if let age, age > snapshot.displayAgeLimit(channel, at: time), let ageText {
            current = false
            caution = true
            status = "Последнее \(ageText) назад"
        } else {
            current = true
            caution = false
            status = (channel.id < 0 ? "Расчёт" : "Замер") + (ageText.map { " · \($0) назад" } ?? "")
        }
    }
}

struct DashWindow: Equatable {
    static let detailSpan = 30.0
    let start: Double
    let end: Double
    var span: Double { max(0.001, end - start) }
    static func detail(around time: Double, latest: Double) -> Self? {
        guard latest > detailSpan else { return nil }
        let start = min(latest - detailSpan, max(0, time - detailSpan / 2))
        return Self(start: start, end: min(latest, start + detailSpan))
    }
    func contains(_ time: Double) -> Bool { start <= time && time <= end }
    func fraction(_ time: Double) -> CGFloat { CGFloat(min(1, max(0, (time - start) / span))) }
    func time(at fraction: CGFloat) -> Double { min(end, start + Double(max(0, fraction)) * span) }
}

private struct DashScale: Equatable {
    let low: Double
    let high: Double
    func fraction(_ value: Double) -> CGFloat {
        guard high > low else { return 0.5 }
        let range = high - low
        let fraction = range.isFinite ? (value - low) / range : (value / 2 - low / 2) / (high / 2 - low / 2)
        return CGFloat(0.94 - min(1, max(0, fraction)) * 0.88)
    }
}

private enum DashPlot {
    static let left: CGFloat = 43
    static let right: CGFloat = 10
    static let bottom: CGFloat = 19
    static let top: CGFloat = 5
    static func area(_ size: CGSize) -> CGRect {
        CGRect(x: left, y: top, width: max(1, size.width - left - right), height: max(1, size.height - top - bottom))
    }
}

// Limit the paths to the width of the canvas. Keep the extrema in their original
// time order, including the run they belong to, so missing samples remain gaps.
private struct DashTrace: View, Equatable {
    let channel: DashChannel
    let samples: [Sample]
    let window: DashWindow
    let scale: DashScale
    let dashed: Bool
    let liveLimit: Double?

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.channel == rhs.channel, lhs.window == rhs.window, lhs.scale == rhs.scale,
              lhs.dashed == rhs.dashed, lhs.liveLimit == rhs.liveLimit,
              lhs.samples.count == rhs.samples.count else { return false }
        return lhs.samples.withUnsafeBufferPointer { a in
            rhs.samples.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
        }
    }

    private struct TracePoint {
        let index: Int
        let run: Int
        let value: Double
        let location: CGPoint
    }

    var body: some View {
        Canvas { context, size in
            let rect = DashPlot.area(size)
            var path = Path(), dots = Path()
            var group = -1, bin = -1
            var first: TracePoint?, low: TracePoint?, high: TracePoint?, last: TracePoint?, drawn: TracePoint?
            func flush() {
                let points = [first, low, high, last].compactMap { $0 }.sorted { $0.index < $1.index }
                for p in points where p.index != drawn?.index {
                    if drawn?.run == p.run {
                        path.addLine(to: p.location)
                    } else {
                        path.move(to: p.location)
                        dots.addEllipse(in: CGRect(x: p.location.x - 1.2, y: p.location.y - 1.2, width: 2.4, height: 2.4))
                    }
                    drawn = p
                }
                first = nil; low = nil; high = nil; last = nil
            }
            var lower = 0, upper = samples.count
            while lower < upper {
                let mid = lower + (upper - lower) / 2
                if samples[mid].time < window.start { lower = mid + 1 } else { upper = mid }
            }
            for i in lower..<samples.count {
                let sample = samples[i]
                if sample.time > window.end { break }
                guard let value = sample.value, value.isFinite else { continue }
                if i == lower || !DashboardSnapshot.joinsPrevious(samples, at: i, channel: channel, liveLimit: liveLimit) {
                    group += 1
                }
                let x = rect.width * window.fraction(sample.time)
                if Int(x) != bin { flush(); bin = Int(x) }
                let point = TracePoint(index: i, run: group, value: value,
                                       location: CGPoint(x: rect.minX + x, y: rect.minY + rect.height * scale.fraction(value)))
                if first == nil { first = point }
                if value < (low?.value ?? .infinity) { low = point }
                if value > (high?.value ?? -.infinity) { high = point }
                last = point
            }
            flush()
            let tint = GraphicsContext.Shading.color(DashInk.color(channel))
            context.stroke(path, with: tint, style: StrokeStyle(lineWidth: dashed ? 1.35 : 1.8,
                           lineCap: .round, lineJoin: .round, dash: dashed ? [4, 3] : []))
            context.fill(dots, with: tint)
        }
        .accessibilityHidden(true)
    }
}

/// The live dashboard scrolls over the last minute. Keep the whole observed
/// warm-up visible above it, including breaks and the exact threshold samples.
struct WarmupCurve: View {
    let window: DashWindow
    let samples: [Sample]
    let peak: Double
    let markers: [Sample]

    var body: some View {
        let minimum = samples.lazy.compactMap(\.value).min() ?? peak
        let low = (minimum / 10).rounded(.down) * 10
        let high = max(low + 10, (peak / 10).rounded(.up) * 10)
        let scale = DashScale(low: low, high: high)
        ZStack {
            Canvas { context, size in
                let plot = DashPlot.area(size)
                for value in [low, (low + high) / 2, high] {
                    let y = plot.minY + plot.height * scale.fraction(value)
                    let label = Text(dashNumber(value, 0) + "°").font(.caption.monospacedDigit()).foregroundColor(DashInk.muted)
                    context.draw(label, at: CGPoint(x: plot.minX - 8, y: y), anchor: .trailing)
                    var line = Path()
                    line.move(to: CGPoint(x: plot.minX, y: y))
                    line.addLine(to: CGPoint(x: plot.maxX, y: y))
                    context.stroke(line, with: .color(DashInk.grid), lineWidth: 1)
                }
                for index in 0...4 {
                    let fraction = Double(index) / 4
                    let clock = dashClock(window.span * fraction, precise: window.span < 5)
                    let label = Text(clock).font(.caption2.monospacedDigit()).foregroundColor(DashInk.muted)
                    context.draw(label, at: CGPoint(x: plot.minX + plot.width * fraction, y: size.height),
                                 anchor: UnitPoint(x: fraction, y: 1))
                }
            }
            DashTrace(channel: .coolant, samples: samples, window: window, scale: scale, dashed: false, liveLimit: nil)
            Canvas { context, size in
                let plot = DashPlot.area(size)
                for point in markers {
                    guard let value = point.value else { continue }
                    let x = plot.minX + plot.width * window.fraction(point.time)
                    let y = plot.minY + plot.height * scale.fraction(value)
                    let dot = Path(ellipseIn: CGRect(x: x - 3.5, y: y - 3.5, width: 7, height: 7))
                    context.fill(dot, with: .color(DashInk.panel))
                    context.stroke(dot, with: .color(DashInk.mint), lineWidth: 2)
                }
            }
        }
        .accessibilityLabel("Температура охлаждающей жидкости от начала наблюдения за работающим двигателем")
        .accessibilityValue("От \(dashNumber(minimum, 0)) до \(dashNumber(peak, 0)) °C")
    }
}

struct DashboardCharts: View {
    let snapshot: DashboardSnapshot
    let end: Double
    let live: Bool
    var profile: OBDProfile? = nil
    var afm: AFMTimeline? = nil
    var afmSimulated = false
    var markAFM: ((AFMMode) -> Void)? = nil
    var afmOnly = false
    var focus: DashboardFocus? = nil
    @StateObject private var cursor = DashCursor()
    @Environment(\.timeZone) private var zone

    private var latest: Double { end.isFinite ? max(0, end) : 0 }
    private var time: Double { min(latest, max(0, cursor.time ?? latest)) }
    private var window: DashWindow { cursor.window(latest: latest, live: live) }
    private var channels: [DashChannel] { snapshot.channels }
    private var shown: [DashChannel] {
        cursor.selected ?? snapshot.defaultCharts(live: live, profile: profile)
    }
    private var choices: [DashChannel] {
        let recorded = channels
        let seen = Set(recorded)
        return recorded + DashChannel.allCases.filter { !seen.contains($0) }
    }
    private func pin(_ value: Double) {
        cursor.pin(value, latest: latest, live: live)
    }
    private func replace(_ old: DashChannel, with channel: DashChannel) {
        var result = shown
        guard let i = result.firstIndex(of: old) else { return }
        if let other = result.firstIndex(of: channel) { result.swapAt(i, other) } else { result[i] = channel }
        cursor.selected = result
    }

    @ViewBuilder private var cylinderPanel: some View {
        if let afm {
            AFMPanel(timeline: afm, time: time, simulated: afmSimulated,
                     mark: cursor.time == nil ? markAFM : nil, duration: latest, onSelect: pin)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            controls
            if profile != .thermostat { cylinderPanel }
            if (!afmOnly || !channels.isEmpty) && (!cursor.tableOnly || channels.isEmpty) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                    ForEach(shown) { channel in card(channel) }
                }
            }
            if profile == .thermostat { cylinderPanel }
            if !channels.isEmpty { table }
        }
        .foregroundStyle(DashInk.text)
        .onChange(of: focus, initial: true) { _, event in
            cursor.focus(event, latest: latest, live: live, shown: shown)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { clockLabel.fixedSize(); Spacer(); controlButtons.fixedSize() }
                VStack(alignment: .leading, spacing: 8) { clockLabel; controlButtons }
            }
            HStack(spacing: 10) {
                Text(dashClock(0))
                Slider(value: Binding(get: { time }, set: { pin($0) }), in: 0...max(latest, 0.001))
                    .tint(DashInk.mint).disabled(latest <= 0)
                    .accessibilityLabel("Общий курсор по времени поездки")
                    .accessibilityValue(dashClock(time, precise: true))
                Text(dashClock(latest))
                if !live, latest > DashWindow.detailSpan, focus != nil || cursor.detail != nil {
                    Button { cursor.toggleDetail(latest: latest) } label: {
                        if cursor.detail == nil {
                            Label("30 с", systemImage: "plus.magnifyingglass")
                        } else {
                            Label("Вся поездка", systemImage: "minus.magnifyingglass")
                        }
                    }
                    .controlSize(.small)
                    .help("Изменить масштаб графиков вокруг курсора. Ползунок охватывает всю поездку.")
                }
            }.font(.caption.monospacedDigit()).foregroundStyle(DashInk.muted)
        }
        .padding(.horizontal, 14).padding(.vertical, 10).dashPanel()
    }

    private var clockLabel: some View {
        let packet = snapshot.packet(at: time)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Image(systemName: "scope").foregroundStyle(DashInk.mint)
                Text(cursor.time == nil ? (live ? "Сейчас" : "Конец записи") : "Курсор").foregroundStyle(DashInk.muted)
                Text(dashClock(time, precise: true)).font(.system(.body, design: .monospaced).weight(.semibold))
            }.font(.callout)
            if let packet, let wall = packet.formatted(in: zone) {
                Text("\(packet.source.label) · \(wall)")
                    .font(.caption.monospacedDigit()).foregroundStyle(DashInk.muted)
                    .help("Последний пакет до курсора включительно · +\(fullDecimal(packet.elapsed)) с\n\(packet.formatted(in: .gmt) ?? wall)")
            }
        }
    }

    private func sampleTime(_ sample: Sample) -> String {
        let relative = "+\(fullDecimal(sample.time)) с"
        guard let packet = snapshot.packet(for: sample), let wall = packet.formatted(in: zone) else { return relative }
        return "\(packet.source.label) · \(wall) · \(relative)"
    }

    private func readingHelp(_ channel: DashChannel, _ reading: DashReading) -> String {
        var details = [channel.title]
        if let explanation = channel.explanation { details.append(explanation) }
        if let sample = reading.sample {
            details.append(fullDecimal(sample.value) + (channel.unit.isEmpty ? "" : " " + channel.unit))
            details.append(sampleTime(sample))
        }
        if let last = snapshot.lastSample(channel, at: time), last.value == nil {
            details.append((channel.id < 0 ? "Нет оценки · " : "Ошибка чтения · ") + sampleTime(last))
        } else if reading.sample == nil {
            details.append(reading.status)
        }
        return details.joined(separator: "\n")
    }

    @ViewBuilder private var controlButtons: some View {
        HStack(spacing: 8) {
            Button {
                if let peak = snapshot.peak(.power) {
                    if !shown.contains(.power) { cursor.selected = [.power] + shown }
                    cursor.tableOnly = false
                    pin(peak.time)
                }
            } label: {
                if let value = snapshot.peak(.power)?.value, cursor.time == nil {
                    Label("Пик \(dashNumber(value, 1)) л.с.", systemImage: "diamond")
                } else {
                    Label("К пику", systemImage: "diamond")
                }
            }
            .disabled(snapshot.peak(.power) == nil).help("Перейти к первому максимуму расчётной мощности за поездку.")
            Button(live ? "К текущему" : "К концу") { cursor.reset() }
                .disabled(cursor.time == nil && cursor.detail == nil)
            Button {
                cursor.tableOnly.toggle()
            } label: {
                Label(cursor.tableOnly ? "Графики" : "Таблица", systemImage: cursor.tableOnly ? "chart.xyaxis.line" : "tablecells")
            }.disabled(channels.isEmpty)
            Menu {
                ForEach(choices.filter { !shown.contains($0) }) { channel in
                    Button(channel.title) { cursor.tableOnly = false; cursor.selected = shown + [channel] }
                }
            } label: { Label("График", systemImage: "plus") }
            .fixedSize().disabled(choices.allSatisfy(shown.contains))
        }.controlSize(.small)
    }

    private func card(_ channel: DashChannel) -> some View {
        let peer = snapshot.companion(for: channel)
        let reading = DashReading(channel, snapshot: snapshot, at: time, live: live)
        let statistics = snapshot.stats(channel, through: time)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 2).fill(DashInk.color(channel)).frame(width: 4, height: 15)
                Menu {
                    ForEach(choices) { choice in
                        Button { replace(channel, with: choice) } label: {
                            if channel == choice { Label(choice.title, systemImage: "checkmark") } else { Text(choice.title) }
                        }
                    }
                    if shown.count > 1 {
                        Divider()
                        Button("Убрать график") { cursor.selected = shown.filter { $0 != channel } }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(channel.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(DashInk.muted)
                    }
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Выбрать канал графика: \(channel.title)")
                Spacer(minLength: 0)
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(dashNumber(reading.sample?.value, channel.decimals)).font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(reading.current ? DashInk.text : DashInk.muted)
                Text(channel.unit).font(.caption).foregroundStyle(DashInk.muted)
                Spacer(minLength: 0)
                Text(reading.status).font(.caption2).foregroundStyle(reading.caution ? Color.orange : DashInk.muted)
                    .multilineTextAlignment(.trailing).lineLimit(2)
            }.monospacedDigit().help(readingHelp(channel, reading))
            if let peer {
                let other = DashReading(peer, snapshot: snapshot, at: time, live: live)
                HStack(spacing: 5) {
                    Text("┄").foregroundStyle(DashInk.color(peer))
                    Text(peer.title).lineLimit(1)
                    Text(dashNumber(other.sample?.value, peer.decimals) + " " + peer.unit).monospacedDigit()
                        .help(readingHelp(peer, other))
                    Spacer(minLength: 0)
                    if !other.current { Text(other.status).lineLimit(1).foregroundStyle(Color.orange).help(other.status) }
                }.font(.caption2).foregroundStyle(DashInk.muted)
            }
            plot(channel, peer: peer).frame(height: 89)
            HStack(spacing: 12) {
                statistic("Мин", statistics?.min, channel)
                statistic("Сред", statistics?.mean, channel)
                statistic("Макс", statistics?.max, channel)
            }.lineLimit(1).minimumScaleFactor(0.8)
                .help("Статистика по измерениям этого канала с начала поездки до курсора.")
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .topLeading).dashPanel()
    }

    private func statistic(_ label: String, _ value: Double?, _ channel: DashChannel) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(DashInk.muted)
            Text(dashNumber(value, channel.decimals)).monospacedDigit()
        }.font(.caption2)
    }

    private func plot(_ channel: DashChannel, peer: DashChannel?) -> some View {
        let peak = channel == .power ? snapshot.peak(.power) : nil
        let visible = window
        let cursorTime = time
        let markers = [channel, peer].compactMap { item -> (DashChannel, Double, Double)? in
            guard let item, let point = snapshot.lastSample(item, at: cursorTime),
                  let value = point.value, visible.contains(point.time),
                  cursorTime - point.time <= snapshot.displayAgeLimit(item, at: cursorTime) else { return nil }
            return (item, point.time, value)
        }
        func points(_ forChannel: DashChannel) -> [Sample] {
            live ? snapshot.samples(forChannel, from: visible.start, through: visible.end)
                : (snapshot.series[forChannel] ?? [])
        }
        let samples = points(channel)
        let peerSamples = peer.map(points)
        let liveLimit = live ? snapshot.displayAgeLimit(channel, at: visible.end) : nil
        let peerLimit = live ? peer.map { snapshot.displayAgeLimit($0, at: visible.end) } : nil
        var low = Double.infinity
        var high = -Double.infinity
        if live || cursor.detail != nil {
            // Only rescale to the visible measurements. Keep the full archive
            // in DashTrace so it can still check cadence before the left edge.
            let visibleRows = live ? [samples, peerSamples ?? []] : [channel, peer].compactMap { $0 }.map {
                snapshot.samples($0, from: visible.start, through: visible.end)
            }
            for rows in visibleRows {
                for sample in rows {
                    guard let value = sample.value else { continue }
                    low = min(low, value)
                    high = max(high, value)
                }
            }
        } else {
            for item in [channel, peer].compactMap({ $0 }) {
                if let stats = snapshot.stats(item) {
                    low = min(low, stats.min)
                    high = max(high, stats.max)
                }
            }
        }
        let hasData = low.isFinite && high.isFinite
        let scale = DashScale(low: hasData ? low : 0, high: hasData ? high : 1)
        return GeometryReader { proxy in
            let size = proxy.size
            let box = DashPlot.area(size)
            ZStack {
                grid(scale: scale, channel: channel, visible: visible, hasData: hasData)
                if let peer, let peerSamples {
                    DashTrace(channel: peer, samples: peerSamples, window: visible, scale: scale,
                              dashed: true, liveLimit: peerLimit)
                        .equatable()
                }
                DashTrace(channel: channel, samples: samples, window: visible, scale: scale,
                          dashed: false, liveLimit: liveLimit)
                    .equatable()
                Canvas { context, _ in
                    let x = box.minX + visible.fraction(cursorTime) * box.width
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: box.minY))
                    line.addLine(to: CGPoint(x: x, y: box.maxY))
                    context.stroke(line, with: .color(.white.opacity(0.66)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    for (item, stamp, value) in markers {
                        let actualX = box.minX + visible.fraction(stamp) * box.width
                        let y = box.minY + scale.fraction(value) * box.height
                        context.fill(Path(ellipseIn: CGRect(x: actualX - 2.8, y: y - 2.8, width: 5.6, height: 5.6)),
                                     with: .color(DashInk.color(item)))
                    }
                    if let peak, let v = peak.value, visible.contains(peak.time) {
                        let px = box.minX + visible.fraction(peak.time) * box.width
                        let py = box.minY + scale.fraction(v) * box.height
                        var diamond = Path()
                        diamond.move(to: CGPoint(x: px, y: py - 4)); diamond.addLine(to: CGPoint(x: px + 4, y: py))
                        diamond.addLine(to: CGPoint(x: px, y: py + 4)); diamond.addLine(to: CGPoint(x: px - 4, y: py))
                        diamond.closeSubpath()
                        context.fill(diamond, with: .color(DashInk.panel))
                        context.stroke(diamond, with: .color(DashInk.mint), lineWidth: 1.5)
                    }
                }
                if !hasData { Text("Нет измерений").font(.caption2).foregroundStyle(DashInk.muted) }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
                if let peak, let v = peak.value, visible.contains(peak.time),
                   abs(gesture.translation.width) < 4, abs(gesture.translation.height) < 4,
                   abs(gesture.location.x - box.minX - visible.fraction(peak.time) * box.width) < 8,
                   abs(gesture.location.y - box.minY - scale.fraction(v) * box.height) < 8 {
                    pin(peak.time)
                } else {
                    pin(visible.time(at: (gesture.location.x - box.minX) / box.width))
                }
            })
            .accessibilityHidden(true)
        }
    }

    private func grid(scale: DashScale, channel: DashChannel, visible: DashWindow, hasData: Bool) -> some View {
        Canvas { context, size in
            let rect = DashPlot.area(size)
            var rules = Path()
            func label(_ text: String, x: CGFloat, y: CGFloat, anchor: UnitPoint) {
                let text = Text(text).font(.system(size: 9, design: .monospaced)).foregroundStyle(DashInk.muted)
                context.draw(text, at: CGPoint(x: x, y: y), anchor: anchor)
            }
            let levels = scale.high == scale.low ? [scale.low] : [scale.low, scale.low / 2 + scale.high / 2, scale.high]
            for level in levels {
                let y = rect.minY + scale.fraction(level) * rect.height
                rules.move(to: CGPoint(x: rect.minX, y: y)); rules.addLine(to: CGPoint(x: rect.maxX, y: y))
                if hasData { label(dashNumber(level, channel.decimals), x: rect.minX - 5, y: y, anchor: .trailing) }
            }
            for i in 0...2 {
                let fraction = CGFloat(i) / 2
                let x = rect.minX + fraction * rect.width
                rules.move(to: CGPoint(x: x, y: rect.minY)); rules.addLine(to: CGPoint(x: x, y: rect.maxY))
                let t = visible.start + Double(fraction) * (visible.end - visible.start)
                if visible.end > visible.start || i == 0 {
                    label(dashClock(t, precise: visible.span < 3), x: x, y: rect.maxY + 4,
                          anchor: i == 0 ? .topLeading : (i == 2 ? .topTrailing : .top))
                }
            }
            context.stroke(rules, with: .color(DashInk.grid), lineWidth: 0.7)
        }
    }

    private var table: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text("Все параметры").font(.headline)
                Spacer()
                Text("До \(dashClock(time, precise: true))").font(.caption.monospacedDigit()).foregroundStyle(DashInk.muted)
            }
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                    GridRow {
                        ForEach(["Параметр", "Значение", "Мин", "Сред", "Макс", "Состояние"], id: \.self) { title in
                            Text(title).font(.caption2).foregroundStyle(DashInk.muted)
                        }
                    }
                    Divider()
                    ForEach(channels) { ch in
                        let reading = DashReading(ch, snapshot: snapshot, at: time, live: live)
                        let stats = snapshot.stats(ch, through: time)
                        let details = readingHelp(ch, reading)
                        GridRow {
                            Text(ch.title).lineLimit(1).help(details)
                            Text(dashNumber(reading.sample?.value, ch.decimals) + (ch.unit.isEmpty ? "" : " " + ch.unit))
                                .foregroundStyle(reading.current ? DashInk.text : DashInk.muted)
                                .help(details)
                            Text(dashNumber(stats?.min, ch.decimals)).help(fullDecimal(stats?.min))
                            Text(dashNumber(stats?.mean, ch.decimals)).help(fullDecimal(stats?.mean))
                            Text(dashNumber(stats?.max, ch.decimals)).help(fullDecimal(stats?.max))
                            Text(reading.status).foregroundStyle(reading.caution ? Color.orange : DashInk.muted).help(details)
                        }
                    }
                }
                .font(.caption.monospacedDigit()).padding(.bottom, 4)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).dashPanel()
    }
}

private extension View {
    func dashPanel() -> some View {
        background(DashInk.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DashInk.border, lineWidth: 0.65))
    }
}
