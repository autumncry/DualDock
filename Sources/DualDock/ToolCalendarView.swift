import AppKit
import EventKit
import SwiftUI

struct ToolCalendarView: View {
    @Environment(\.dualDockLanguage) private var language
    @ObservedObject var data: ToolDataService
    private let todos: TodoStore?
    private let suppliedCalendar: Calendar?
    private let now: () -> Date
    @State private var selected: Date
    @State private var today: Date
    @State private var previousZone: TimeZone
    @State private var revision = 0
    @State private var result: (DateInterval, Contents)?

    private enum Contents {
        case agenda(ToolCalendarAgenda), notDetermined, denied, unavailable
    }

    private struct Query: Equatable {
        let interval: DateInterval
        let revision: Int
        let enabled: Bool
    }

    init(data: ToolDataService, todos: TodoStore? = nil, calendar: Calendar? = nil,
         now: @escaping () -> Date = Date.init) {
        self.data = data
        self.todos = todos
        self.suppliedCalendar = calendar
        self.now = now
        let initial = calendar ?? ToolCalendarLunarDay.localGregorian()
        let day = initial.startOfDay(for: now())
        _selected = State(initialValue: day)
        _today = State(initialValue: day)
        _previousZone = State(initialValue: initial.timeZone)
    }

    private var calendar: Calendar { data.calendarOptions.weekStart.applying(to: suppliedCalendar ?? ToolCalendarLunarDay.localGregorian()) }
    private var locale: Locale { Locale(identifier: language.rawValue) }
    private var dateStyle: Date.FormatStyle { Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone) }

    var body: some View {
        ToolCardPanel(width: 322, spacing: 10) {
            ToolCardHeading(language("日历", "Calendar"), symbol: "calendar", tint: .orange) {
                Picker(language("日历视图", "Calendar view"), selection: Binding(
                    get: { data.calendarMode },
                    set: { mode in DispatchQueue.main.async { data.setCalendarMode(mode) } }
                )) {
                    Text(language("周", "Week")).tag(ToolCalendarMode.week)
                    Text(language("月", "Month")).tag(ToolCalendarMode.month)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                .accessibilityIdentifier("DualDock.Calendar.View")
                displayMenu
            }

            if let period = ToolCalendarPeriod(containing: selected, mode: data.calendarMode, calendar: calendar) {
                Group {
                    if let todos, data.calendarOptions.showCompletedTodos {
                        CalendarTodoContent(store: todos, day: key(for: selected)) { days, items, tags in
                            periodView(period, completedDays: days, items: items, tags: tags)
                        }
                    } else {
                        periodView(period, completedDays: [], items: [], tags: [])
                    }
                }
                .task(id: Query(interval: period.interval, revision: revision, enabled: data.calendarOptions.showSystemEvents)) {
                    guard data.calendarOptions.showSystemEvents else { result = nil; return }
                    let read = await data.readCalendarEvents(in: period.interval)
                    guard !Task.isCancelled, data.calendarOptions.showSystemEvents else { return }
                    switch read {
                    case .events(let events): result = (period.interval, .agenda(.init(events: events, in: period.interval, calendar: calendar)))
                    case .notDetermined: result = (period.interval, .notDetermined)
                    case .denied: result = (period.interval, .denied)
                    case .unavailable: result = (period.interval, .unavailable)
                    }
                }
            }
        }
        .onChange(of: data.calendar.readAccess) { _, _ in
            if data.calendarOptions.showSystemEvents { result = nil; revision += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
            if data.calendarOptions.showSystemEvents { revision += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshToday()
            if data.calendarOptions.showSystemEvents { revision += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refreshToday() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in refreshToday() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in refreshToday() }
        .onDisappear { result = nil }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("DualDock.Calendar")
    }

    private func option<Value>(_ field: WritableKeyPath<ToolCalendarOptions, Value>) -> Binding<Value> {
        Binding(get: { data.calendarOptions[keyPath: field] }, set: { value in
            var options = data.calendarOptions
            options[keyPath: field] = value
            data.setCalendarOptions(options)
        })
    }

    private var displayMenu: some View {
        Menu {
            Toggle(language("农历", "Chinese lunar dates"), isOn: option(\.showLunar))
            Toggle(language("中国大陆节假日与调休", "Mainland China holidays and workdays"), isOn: option(\.showHolidays))
            Toggle(language("已完成的 ToDo", "Completed ToDos"), isOn: option(\.showCompletedTodos))
            Toggle(language("系统日程", "Mac calendar events"), isOn: option(\.showSystemEvents))
            Divider()
            Picker(language("每周起始日", "First day of week"), selection: option(\.weekStart)) {
                Text(language("跟随系统", "System default")).tag(ToolCalendarWeekStart.system)
                Text(language("周一", "Monday")).tag(ToolCalendarWeekStart.monday)
                Text(language("周日", "Sunday")).tag(ToolCalendarWeekStart.sunday)
            }
        } label: {
            Image(systemName: "slider.horizontal.3").frame(width: 20, height: 22)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(language("日历显示选项", "Calendar display options"))
        .accessibilityLabel(language("日历显示选项", "Calendar display options"))
        .accessibilityIdentifier("DualDock.Calendar.Options")
    }

    private func refreshToday() {
        let cal = calendar
        let newDay = cal.startOfDay(for: now())
        if selected == today { selected = newDay }
        else if previousZone != cal.timeZone {
            var previous = cal
            previous.timeZone = previousZone
            if let sameDay = cal.date(from: previous.dateComponents([.year, .month, .day], from: selected)) {
                selected = sameDay
            }
        }
        previousZone = cal.timeZone
        today = newDay
    }

    private func key(for date: Date) -> String { TodoStore.dayKey(for: date, timeZone: calendar.timeZone) }

    private func periodView(_ period: ToolCalendarPeriod, completedDays: Set<String>, items: [TodoItem], tags: [TodoTag]) -> some View {
        let contents = data.calendarOptions.showSystemEvents && result?.0 == period.interval ? result?.1 : nil
        return VStack(alignment: .leading, spacing: 9) {
            titleBar(period)
            dateGrid(period, contents: contents, completedDays: completedDays)
            Divider()
            selectedDateHeading
            if data.calendarOptions.showCompletedTodos {
                completedList(items, tags: tags)
            }
            if data.calendarOptions.showSystemEvents {
                agenda(contents)
            }
        }
    }

    private func titleBar(_ period: ToolCalendarPeriod) -> some View {
        HStack(spacing: 4) {
            Text(periodTitle(period)).font(.system(size: 15, weight: .semibold))
            Spacer(minLength: 0)
            navigationButton("chevron.left", data.calendarMode == .week ? language("上一周", "Previous week") : language("上个月", "Previous month"), by: -1)
            Button(language("今天", "Today")) { selected = calendar.startOfDay(for: now()) }
                .controlSize(.small)
            navigationButton("chevron.right", data.calendarMode == .week ? language("下一周", "Next week") : language("下个月", "Next month"), by: 1)
        }
    }

    private func periodTitle(_ period: ToolCalendarPeriod) -> String {
        guard data.calendarMode == .week, let finalDay = period.days.last else {
            return selected.formatted(dateStyle.year().month(.wide))
        }
        let format = DateIntervalFormatter()
        format.locale = locale
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.dateTemplate = "MMMd"
        return format.string(from: period.interval.start, to: finalDay)
    }

    private func navigationButton(_ symbol: String, _ title: String, by amount: Int) -> some View {
        Button {
            if let date = calendar.date(byAdding: data.calendarMode.component, value: amount, to: selected) {
                selected = calendar.startOfDay(for: date)
            }
        } label: {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                .frame(width: 21, height: 21).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(title).help(title)
    }

    private func dateGrid(_ period: ToolCalendarPeriod, contents: Contents?, completedDays: Set<String>) -> some View {
        let labels = ToolCalendarPeriod.weekdayLabels(in: calendar, locale: locale)
        let height: CGFloat = data.calendarOptions.showLunar ? 37 : 27
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 7), spacing: 2) {
            ForEach(labels.indices, id: \.self) { i in
                Text(labels[i]).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary).frame(height: 17)
            }
            ForEach(0..<period.leadingSlots, id: \.self) { _ in Color.clear.frame(height: height).accessibilityHidden(true) }
            ForEach(period.days, id: \.self) { date in
                let events: Int = {
                    if case .agenda(let agenda) = contents { return agenda.byDay[date]?.count ?? 0 }
                    return 0
                }()
                let dayKey = key(for: date)
                let holiday = data.calendarOptions.showHolidays ? ChinaHolidaySchedule.annotation(for: dayKey) : nil
                let lunar = data.calendarOptions.showLunar ? ToolCalendarLunarDay(date: date, calendar: calendar) : nil
                let completed = completedDays.contains(dayKey)
                let isToday = calendar.isDate(today, inSameDayAs: date)
                let isSelected = calendar.isDate(selected, inSameDayAs: date)
                Button { selected = date } label: {
                    CalendarDayLabel(number: calendar.component(.day, from: date), language: language,
                                     selected: isSelected, today: isToday, height: height, lunar: lunar, holiday: holiday,
                                     events: events > 0, completed: completed)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(date.formatted(dateStyle.year().month().day().weekday(.wide)))
                .accessibilityValue([isToday ? language("今天", "Today") : nil, lunar?.full(in: language),
                                     holiday.map(holidayLabel), completed ? language("有已完成待办", "Completed ToDos") : nil,
                                     events > 0 ? language("\(events) 项日程", "\(events) events") : nil]
                    .compactMap { $0 }.joined(separator: ", "))
                .accessibilityIdentifier("DualDock.Calendar.Day." + dayKey)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private var selectedDateHeading: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(selected.formatted(dateStyle.month(.wide).day().weekday(.wide))).font(ToolCardStyle.title)
            if data.calendarOptions.showLunar, let lunar = ToolCalendarLunarDay(date: selected, calendar: calendar) {
                Text(lunar.full(in: language)).font(ToolCardStyle.caption).foregroundStyle(.secondary)
            }
            if data.calendarOptions.showHolidays {
                if let holiday = ChinaHolidaySchedule.annotation(for: key(for: selected)) {
                    Text(holidayLabel(holiday)).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(holiday.isWorkday ? Color.blue : .orange)
                } else if !ChinaHolidaySchedule.covers(calendar.component(.year, from: selected)) {
                    Text(language("该年放假调休安排未收录", "Holiday schedule unavailable for this year"))
                        .font(ToolCardStyle.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func holidayLabel(_ holiday: ChinaHolidaySchedule.Annotation) -> String {
        holiday.name(in: language) + " · " + (holiday.isWorkday ? language("调休上班", "Makeup workday") : language("放假", "Day off"))
    }

    private func completedList(_ items: [TodoItem], tags: [TodoTag]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(language("已完成的 ToDo", "Completed ToDos"), systemImage: "checkmark.circle")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            if items.isEmpty {
                Text(language("当天没有完成事项", "No ToDos completed on this day")).font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(items) { item in
                            let tagNames = tags.filter { item.tagIDs.contains($0.id) }.map(\.name)
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "checkmark").foregroundStyle(.green).accessibilityHidden(true)
                                Text(item.title).lineLimit(1)
                                Spacer(minLength: 4)
                                if !tagNames.isEmpty {
                                    Text(tagNames.map { "#" + $0 }.joined(separator: " ")).lineLimit(1)
                                        .font(ToolCardStyle.caption).foregroundStyle(.secondary)
                                }
                            }
                            .font(.system(size: 12)).frame(minHeight: 18)
                            .accessibilityElement(children: .combine)
                            .help(([item.title] + tagNames).joined(separator: " · "))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: CGFloat(min(items.count, 4) * 22))
            }
        }
        .accessibilityIdentifier("DualDock.Calendar.Completed")
    }

    @ViewBuilder private func agenda(_ contents: Contents?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(language("系统日程", "Mac calendar events")).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button(language("打开日历", "Open Calendar")) { _ = DockToolsStore.openApp("com.apple.iCal") }.controlSize(.small)
            }
            switch contents {
            case .agenda(let agenda):
                let events = agenda.byDay[calendar.startOfDay(for: selected)] ?? []
                if events.isEmpty {
                    Text(language("当天没有日程", "No events on this day")).font(.callout).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(events.indices, id: \.self) { i in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(timeLabel(events[i])).foregroundStyle(.secondary).monospacedDigit()
                                    Text(events[i].title.isEmpty ? language("无标题日程", "Untitled event") : events[i].title)
                                        .frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
                                }.font(.system(size: 12)).frame(minHeight: 18).help(events[i].title)
                            }
                        }
                    }.frame(height: CGFloat(min(events.count, 4) * 22))
                }
            case .notDetermined:
                Button(language("授权读取日程", "Allow Calendar Access"), action: data.authorizeCalendar)
                    .controlSize(.small).disabled(data.calendarBusy)
            case .denied:
                Button(language("打开日历隐私设置", "Calendar Privacy Settings")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                        NSWorkspace.shared.open(url)
                    }
                }.controlSize(.small)
            case .unavailable:
                Text(language("日程暂不可用", "Events are unavailable")).font(.callout).foregroundStyle(.secondary)
                Button(language("重试", "Retry")) { revision += 1 }.controlSize(.small)
            case nil: ProgressView().controlSize(.small)
            }
        }
    }

    private func timeLabel(_ event: ToolCalendarEvent) -> String {
        if event.allDay { return language("全天", "All day") }
        if event.start < calendar.startOfDay(for: selected) { return language("跨日", "Ongoing") }
        return event.start.formatted(dateStyle.hour().minute())
    }
}

private struct CalendarTodoContent<Content: View>: View {
    @ObservedObject var store: TodoStore
    let day: String
    @ViewBuilder var content: (Set<String>, [TodoItem], [TodoTag]) -> Content

    var body: some View { content(store.completedDays, store.completed(on: day), store.tags) }
}

private struct CalendarDayLabel: View {
    let number: Int
    let language: AppLanguage
    let selected: Bool
    let today: Bool
    let height: CGFloat
    let lunar: ToolCalendarLunarDay?
    let holiday: ChinaHolidaySchedule.Annotation?
    let events: Bool
    let completed: Bool

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: String(number))
                .font(.system(size: 12, weight: today || selected ? .bold : .regular)).monospacedDigit()
            if let lunar {
                Text(lunar.short(in: language)).font(.system(size: 9)).lineLimit(1)
                    .foregroundStyle(selected ? Color.white.opacity(0.88) : .secondary)
            }
        }
        .foregroundStyle(selected ? Color.white : (today ? .accentColor : .primary))
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity).frame(height: height)
        .background(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            if today && !selected { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 1) }
        }
        .overlay(alignment: .topTrailing) {
            if let holiday {
                Text(holiday.isWorkday ? language("班", "W") : language("休", "H"))
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(selected ? Color.white : (holiday.isWorkday ? .blue : .orange))
                    .padding(.trailing, 1)
            }
        }
        .overlay(alignment: .bottom) {
            HStack(spacing: 3) {
                if events { Circle().fill(selected ? Color.white : .orange).frame(width: 3, height: 3) }
                if completed { Image(systemName: "checkmark").font(.system(size: 6, weight: .bold)).foregroundStyle(selected ? Color.white : .green) }
            }.frame(height: 5).padding(.bottom, 1)
        }
        .contentShape(Rectangle())
    }
}
