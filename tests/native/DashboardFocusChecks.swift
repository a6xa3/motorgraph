import Foundation

@main
enum DashboardFocusChecks {
    static func main() {
        let cursor = DashCursor()
        let channels: [DashChannel] = [.rpm, .lambda, .speed]
        let duration = 180.0
        let event = DashboardFocus(time: 83.123456, channel: .lambda)
        func select(_ focus: DashboardFocus?, live: Bool = false) {
            cursor.focus(focus, latest: duration, live: live, shown: cursor.selected ?? channels)
        }
        func window() -> DashWindow { cursor.window(latest: duration, live: false) }

        cursor.tableOnly = true
        select(nil)
        select(event, live: true)
        precondition(cursor.tableOnly && cursor.selected == nil && cursor.time == nil)
        precondition(window() == DashWindow(start: 0, end: duration))

        select(event)
        precondition(cursor.time == event.time && !cursor.tableOnly)
        precondition(cursor.selected == [.lambda, .rpm, .speed])
        let detail = window()
        precondition(detail.span == 30 && abs(detail.fraction(event.time) - 0.5) < 1e-12)
        precondition(detail.time(at: 0) == detail.start && detail.time(at: 1) == detail.end)
        precondition(detail.contains(detail.end) && !detail.contains(duration))
        cursor.pin(detail.time(at: 0.7), latest: duration, live: false)
        precondition(cursor.time != event.time && window() == detail, "Dragging must not pan the plot")

        let repeatClick = DashboardFocus(time: event.time, channel: event.channel)
        precondition(repeatClick != event)
        select(repeatClick)
        precondition(cursor.time == event.time && window() == detail)
        precondition(cursor.selected == [.lambda, .rpm, .speed])
        cursor.toggleDetail(latest: duration)
        precondition(cursor.time == event.time && window() == DashWindow(start: 0, end: duration))
        cursor.toggleDetail(latest: duration)
        precondition(window() == detail)

        select(DashboardFocus(time: 1, channel: .power))
        precondition(cursor.selected == [.power, .lambda, .rpm, .speed])
        precondition(window() == DashWindow(start: 0, end: 30))
        cursor.pin(duration, latest: duration, live: false)
        precondition(window() == DashWindow(start: 150, end: 180))
        cursor.reset()
        precondition(cursor.time == nil && cursor.detail == nil && cursor.selected?.first == .power)
        precondition(DashWindow.detail(around: 5, latest: 30) == nil)

        cursor.pin(145, latest: duration, live: true)
        precondition(cursor.window(latest: 190, live: true) == DashWindow(start: 120, end: 180))
        cursor.reset()
        precondition(cursor.window(latest: 190, live: true) == DashWindow(start: 130, end: 190))
        print("Dashboard event selection, zoom, navigation and live cursor passed")
    }
}
