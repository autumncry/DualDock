import AppKit
import SwiftUI

struct CalendarShelfFace: View {
    @Environment(\.dualDockLanguage) private var language
    @ObservedObject var data: ToolDataService
    let span: Int
    let horizontal: Bool
    @State private var today = ToolCalendarLunarDay.localGregorian().startOfDay(for: .now)

    private var calendar: Calendar { ToolCalendarLunarDay.localGregorian() }
    private var format: Date.FormatStyle {
        Date.FormatStyle(locale: Locale(identifier: language.rawValue), calendar: calendar, timeZone: calendar.timeZone)
    }

    var body: some View {
        let labels = readings
        GeometryReader { g in
            let compact = span == 1 || (horizontal ? g.size.width < 60 : g.size.height < 56)
            let row = horizontal && !compact
            let layout = row ? AnyLayout(HStackLayout(spacing: 5)) : AnyLayout(VStackLayout(spacing: 2))
            layout {
                VStack(spacing: 0) {
                    Color.orange.frame(height: 4)
                    Text(verbatim: String(calendar.component(.day, from: today)))
                        .font(.system(size: compact ? 12 : 13, weight: .semibold, design: .rounded))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(width: compact ? 22 : 25, height: compact ? 21 : 24)
                .background(.orange.opacity(0.12)).clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.orange.opacity(0.65), lineWidth: 1))
                if !compact {
                    VStack(alignment: row ? .leading : .center, spacing: 1) {
                        Text(labels.0).font(ToolCardStyle.faceValue).lineLimit(1).minimumScaleFactor(0.8)
                        if min(g.size.width, g.size.height) >= 35 {
                            Text(labels.1).font(ToolCardStyle.faceCaption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: row ? .leading : .center)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(language("日历", "Calendar"))
        .accessibilityValue(labels.0 + " · " + labels.1)
        .help(labels.0 + " · " + labels.1)
        .onAppear { updateDay() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in updateDay() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in updateDay() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in updateDay() }
    }

    private func updateDay() { today = calendar.startOfDay(for: .now) }

    private var readings: (String, String) {
        let date = today.formatted(format.month(.abbreviated).day())
        if data.calendarOptions.showSystemEvents, case .upcoming(let event, let start, let allDay) = data.calendar {
            let day = start.formatted(format.weekday(.abbreviated))
            if allDay { return (event, day + " · " + language("全天", "All day")) }
            let time = start.formatted(format.hour().minute())
            return (event, calendar.isDate(start, inSameDayAs: today) ? time : day + " " + time)
        }
        if data.calendarOptions.showHolidays,
           let holiday = ChinaHolidaySchedule.annotation(for: TodoStore.dayKey(for: today, timeZone: calendar.timeZone)) {
            return (date, holiday.name(in: language) + (holiday.isWorkday ? language(" · 班", " · Work") : ""))
        }
        if data.calendarOptions.showLunar, let lunar = ToolCalendarLunarDay(date: today, calendar: calendar) {
            return (date, lunar.full(in: language))
        }
        return (date, today.formatted(format.weekday(.wide)))
    }
}
