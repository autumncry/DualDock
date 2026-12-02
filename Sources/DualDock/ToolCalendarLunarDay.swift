import Foundation

/// A lunar annotation for the civil date printed in a Gregorian day cell.
/// Converting the displayed year/month/day at noon in China keeps that cell's
/// annotation stable when the Mac uses a timezone on the other side of midnight.
struct ToolCalendarLunarDay: Equatable {
    let month: Int
    let day: Int
    let isLeapMonth: Bool

    private static let china = TimeZone(identifier: "Asia/Shanghai")!
    private static let gregorianInChina: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = china
        return calendar
    }()
    private static let chinese: Calendar = {
        var calendar = Calendar(identifier: .chinese)
        calendar.timeZone = china
        return calendar
    }()
    private static let monthNames = ["正", "二", "三", "四", "五", "六", "七", "八", "九", "十", "冬", "腊"]
    private static let digits = ["", "一", "二", "三", "四", "五", "六", "七", "八", "九", "十"]

    init?(date: Date, calendar: Calendar) {
        var components = calendar.dateComponents([.year, .month, .day], from: date)
        components.hour = 12
        guard let noon = Self.gregorianInChina.date(from: components) else { return nil }
        let lunar = Self.chinese.dateComponents([.month, .day, .isLeapMonth], from: noon)
        guard let month = lunar.month, (1...12).contains(month),
              let day = lunar.day, (1...30).contains(day) else { return nil }
        self.month = month
        self.day = day
        isLeapMonth = lunar.isLeapMonth == true
    }

    private var chineseMonth: String { (isLeapMonth ? "闰" : "") + Self.monthNames[month - 1] + "月" }

    private var chineseDay: String {
        switch day {
        case 1...10: return "初" + Self.digits[day]
        case 11...19: return "十" + Self.digits[day - 10]
        case 20: return "二十"
        case 21...29: return "廿" + Self.digits[day - 20]
        default: return "三十"
        }
    }

    func short(in language: AppLanguage) -> String {
        if language == .simplifiedChinese { return day == 1 ? chineseMonth : chineseDay }
        if day == 1 { return isLeapMonth ? "Leap " + String(month) : "M" + String(month) }
        return String(day)
    }

    func full(in language: AppLanguage) -> String {
        if language == .simplifiedChinese { return "农历" + chineseMonth + chineseDay }
        return (isLeapMonth ? "Lunar leap month " : "Lunar month ") + String(month) + ", day " + String(day)
    }

    static func localGregorian() -> Calendar {
        let settings = Calendar.autoupdatingCurrent
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = settings.locale
        calendar.timeZone = settings.timeZone
        calendar.firstWeekday = settings.firstWeekday
        calendar.minimumDaysInFirstWeek = settings.minimumDaysInFirstWeek
        return calendar
    }
}
