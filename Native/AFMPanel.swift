import SwiftUI

private enum AFMInk {
    static let eight = Color(red: 0.41, green: 0.81, blue: 1.0)
    static let four = Color(red: 0.43, green: 0.90, blue: 0.72)
    static let muted = Color(red: 0.66, green: 0.72, blue: 0.76)
    static let panel = Color(red: 0.075, green: 0.103, blue: 0.12)

    static func color(_ mode: AFMMode?) -> Color {
        switch mode {
        case .v8: return eight
        case .v4: return four
        default: return muted
        }
    }
}

private func afmClock(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 1)))
}

struct AFMPanel: View {
    let timeline: AFMTimeline
    let time: Double
    let simulated: Bool
    var mark: ((AFMMode) -> Void)? = nil
    var duration: Double? = nil
    var onSelect: ((Double) -> Void)? = nil

    private var observed: AFMEvent? { timeline.last(at: time) }
    private var span: Double { max(0, duration ?? time, time, timeline.events.last?.time ?? 0) }

    private var displayedMode: AFMMode? { observed?.mode }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "engine.combustion").foregroundStyle(AFMInk.color(displayedMode))
                Text("Режим цилиндров").font(.headline)
                Text("AFM").font(.caption.weight(.medium)).foregroundStyle(AFMInk.muted)
                Spacer(minLength: 4)
                if simulated {
                    Label("Симулятор", systemImage: "waveform").font(.caption).foregroundStyle(AFMInk.four)
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 16) {
                    status.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    cylinders
                }
                VStack(alignment: .leading, spacing: 12) { status; cylinders }
            }

            if observed == nil {
                if timeline.events.isEmpty {
                    if !simulated {
                        Text("Прямое чтение V4/V8 на Escalade пока не подтверждено. Пассажир может отметить режим с приборки Trip 1 / Trip 2. Для архива можно открыть лог сканера.")
                            .font(.callout).foregroundStyle(AFMInk.muted).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("Первая отметка позже выбранного времени.")
                        .font(.caption).foregroundStyle(AFMInk.muted)
                }
            }
            if !timeline.events.isEmpty { history }

            if let mark {
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack { Text("Приборка сейчас").foregroundStyle(AFMInk.muted); Spacer(); buttons(mark) }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Приборка сейчас").foregroundStyle(AFMInk.muted)
                        buttons(mark)
                    }
                }.font(.callout)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 12).fill(LinearGradient(
                colors: [AFMInk.color(displayedMode).opacity(0.06), Color.clear],
                startPoint: .topLeading, endPoint: .bottomTrailing))
                .background(AFMInk.panel, in: RoundedRectangle(cornerRadius: 12))
        }
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.12), lineWidth: 1) }
    }

    private var status: some View {
        let event = observed
        let label: String
        switch displayedMode {
        case .v4: label = "V4"
        case .v8: label = "V8"
        case .unknown: label = "Неизвестно"
        default: label = "Нет данных"
        }
        return VStack(alignment: .leading, spacing: 3) {
            Text("Последняя отметка").font(.caption).foregroundStyle(AFMInk.muted)
            Text(label).font(.system(size: displayedMode == .v4 || displayedMode == .v8 ? 38 : 26,
                                     weight: .semibold, design: .rounded))
                .foregroundStyle(AFMInk.color(displayedMode))
            if let event {
                let elapsed = "+" + event.time.formatted(.number.locale(Locale(identifier: "ru_RU"))
                    .precision(.fractionLength(0...3))) + " с"
                Text([sourceName(event.source), event.utc.isEmpty ? elapsed : nil, age(event)]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).monospacedDigit().foregroundStyle(AFMInk.muted)
                    .help(event.utc.isEmpty ? "От начала записи " + elapsed : "Время отметки UTC: " + event.utc)
            }
        }
    }

    private func sourceName(_ source: AFMSource) -> String {
        switch source {
        case .ecu: return "Из лога сканера"
        case .cluster: return "Вручную · приборка"
        case .simulation: return "Симуляция"
        }
    }

    private func age(_ event: AFMEvent) -> String {
        let age = max(0, time - event.time)
        if age < 0.05 { return "на курсоре" }
        if age >= 60 { return afmClock(age) + " до курсора" }
        return age.formatted(.number.locale(Locale(identifier: "ru_RU")).precision(.fractionLength(1))) + " с до курсора"
    }

    private var cylinders: some View {
        let mode = displayedMode
        return VStack(alignment: .leading, spacing: 6) {
            Text("Цилиндры в отмеченном режиме").font(.caption).foregroundStyle(AFMInk.muted)
            HStack(spacing: 3) {
                ForEach(1...8, id: \.self) { cylinder in
                    let active = mode == .v8 || (mode == .v4 && [2, 3, 5, 8].contains(cylinder))
                    let color = AFMInk.color(mode)
                    Text(String(cylinder)).font(.system(.caption, design: .monospaced).weight(.semibold))
                        .frame(width: 23, height: 29)
                        .foregroundStyle(active ? color : AFMInk.muted)
                        .background(active ? color.opacity(0.14) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .overlay {
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(active ? color.opacity(0.75) : .white.opacity(0.21),
                                              style: StrokeStyle(lineWidth: 1, dash: active ? [] : [2, 2]))
                        }
                }
            }.accessibilityElement(children: .ignore)
                .accessibilityLabel(mode == .v8 ? "Работают все восемь цилиндров" :
                                    (mode == .v4 ? "Работают цилиндры 2, 3, 5 и 8" : "Режим цилиндров неизвестен"))
        }.fixedSize()
    }

    private func buttons(_ mark: @escaping (AFMMode) -> Void) -> some View {
        HStack(spacing: 7) {
            Button("Отметить V4") { mark(.v4) }.tint(AFMInk.four)
            Button("Отметить V8") { mark(.v8) }.tint(AFMInk.eight)
            Button("Не видно") { mark(.unknown) }
        }.buttonStyle(.bordered)
    }

    private var history: some View {
        let upper = span
        var counts: [AFMMode: Int] = [:]
        for event in timeline.events {
            guard event.time <= time else { break }
            counts[event.mode, default: 0] += 1
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text("Отметок до курсора").foregroundStyle(AFMInk.muted)
                Text("V4 · \(counts[.v4, default: 0])").foregroundStyle(AFMInk.four)
                Text("V8 · \(counts[.v8, default: 0])").foregroundStyle(AFMInk.eight)
                if let missing = counts[.unknown] {
                    Text("Неизвестно · \(missing)").foregroundStyle(AFMInk.muted)
                }
            }.font(.caption).monospacedDigit()
            HStack(alignment: .top, spacing: 9) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("V8").foregroundStyle(AFMInk.eight)
                    Text("?").foregroundStyle(AFMInk.muted)
                    Text("V4").foregroundStyle(AFMInk.four)
                }.font(.system(size: 10, weight: .medium, design: .monospaced)).frame(height: 44)
                VStack(spacing: 2) {
                    GeometryReader { proxy in
                        let inset = 4.0
                        let width = max(1, proxy.size.width - 2 * inset)
                        Canvas { context, size in
                            let center = size.height / 2
                            let step = size.height / 3.6
                            func x(_ instant: Double) -> Double {
                                inset + width * min(1, max(0, instant / max(0.001, upper)))
                            }
                            for y in [center - step, center, center + step] {
                                var line = Path()
                                line.move(to: CGPoint(x: inset, y: y))
                                line.addLine(to: CGPoint(x: width + inset, y: y))
                                context.stroke(line, with: .color(.white.opacity(0.12)), lineWidth: 1)
                            }
                            var cursor = Path()
                            cursor.move(to: CGPoint(x: x(time), y: 0))
                            cursor.addLine(to: CGPoint(x: x(time), y: size.height))
                            context.stroke(cursor, with: .color(.white.opacity(0.5)),
                                           style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                            // Dense scanner samples can share one pixel in a long trip. Draw that dot once.
                            var previous: [AFMMode: Int] = [:]
                            var beforeCursor = true
                            for event in timeline.events {
                                if beforeCursor && event.time > time {
                                    beforeCursor = false
                                    previous.removeAll(keepingCapacity: true)
                                }
                                let position = x(event.time)
                                let column = Int(position.rounded())
                                guard previous[event.mode] != column else { continue }
                                previous[event.mode] = column
                                let y = event.mode == .v8 ? center - step : event.mode == .v4 ? center + step : center
                                let dot = CGRect(x: position - 3, y: y - 3, width: 6, height: 6)
                                context.fill(Path(ellipseIn: dot), with: .color(AFMInk.color(event.mode)
                                    .opacity(beforeCursor ? 1 : 0.38)))
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(coordinateSpace: .local) { location in
                            guard let onSelect else { return }
                            let candidate = upper * min(1, max(0, (location.x - inset) / width))
                            let tolerance = 7 * upper / width
                            let nearest = timeline.events.min { abs($0.time - candidate) < abs($1.time - candidate) }
                            if let nearest, abs(nearest.time - candidate) <= tolerance { onSelect(nearest.time) }
                            else { onSelect(candidate) }
                        }
                    }.frame(height: 44)
                    HStack { Text(afmClock(0)); Spacer(); Text(afmClock(upper)) }
                        .font(.caption2.monospacedDigit()).foregroundStyle(AFMInk.muted)
                }
            }
        }.accessibilityElement(children: .combine)
            .accessibilityLabel("Шкала AFM, отметок: \(timeline.events.count)")
    }
}
