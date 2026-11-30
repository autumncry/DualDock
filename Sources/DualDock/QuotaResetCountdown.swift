import Foundation

/// An elapsed duration, independent of local date rollovers and daylight saving time.
struct QuotaResetCountdown: Equatable {
    let days: Int
    let hours: Int
    let minutes: Int

    init?(reset: Date, now: Date) {
        let total = ceil(reset.timeIntervalSince(now) / 60)
        guard total > 0, total < Double(Int.max) else { return nil }
        let value = Int(total)
        days = value / 1440
        hours = value / 60 % 24
        minutes = value % 60
    }

    var compact: String {
        if days > 0 { return "\(days)d\(hours)h\(minutes)m" }
        if hours > 0 { return "\(hours)h\(minutes)m" }
        return "\(minutes)m"
    }

    var leadingUnit: String {
        if days > 0 { return "\(days)d" }
        if hours > 0 { return "\(hours)h" }
        return "\(minutes)m"
    }

    func detail(in language: AppLanguage) -> String {
        language("倒计时：\(days)天\(hours)时\(minutes)分", "Time remaining: \(days)d \(hours)h \(minutes)m")
    }

    static func resetTime(_ date: Date, in language: AppLanguage, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let locale = Locale(identifier: language.rawValue)
        if language == .simplifiedChinese {
            return date.formatted(Date.VerbatimFormatStyle(
                format: "\(year: .defaultDigits)年\(month: .defaultDigits)月\(day: .defaultDigits)日 \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
                locale: locale, timeZone: timeZone, calendar: Calendar(identifier: .gregorian)))
        }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened,
                                               locale: locale, timeZone: timeZone))
    }
}
