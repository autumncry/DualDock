import Foundation

enum ToolCalendarWeekStart: String, Codable, CaseIterable {
    case system, monday, sunday

    func applying(to calendar: Calendar) -> Calendar {
        var result = calendar
        switch self {
        case .system: break
        case .monday: result.firstWeekday = 2
        case .sunday: result.firstWeekday = 1
        }
        return result
    }
}

struct ToolCalendarOptions: Equatable, Codable {
    var showLunar = false
    var showHolidays = false
    var showCompletedTodos = false
    var showSystemEvents = false
    var weekStart: ToolCalendarWeekStart = .system
}
