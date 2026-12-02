import XCTest
@testable import DualDock

final class ChinaHolidayScheduleTests: XCTestCase {
    func testEveryBundledYearContainsThePublishedRestPeriodsAndReplacementWorkdays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        for (year, expectedRest, expectedWork) in [(2024, 30, 8), (2025, 28, 5), (2026, 33, 6), (2027, 29, 5)] {
            var day = try XCTUnwrap(calendar.date(from: .init(year: year, month: 1, day: 1)))
            var rest = 0, work = 0
            while calendar.component(.year, from: day) == year {
                if let item = ChinaHolidaySchedule.annotation(for: TodoStore.dayKey(for: day, timeZone: calendar.timeZone)) {
                    if item.isWorkday { work += 1 } else { rest += 1 }
                }
                day = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: day))
            }
            XCTAssertTrue(ChinaHolidaySchedule.covers(year))
            XCTAssertEqual(rest, expectedRest, "Holiday days in \(year)")
            XCTAssertEqual(work, expectedWork, "Working weekends in \(year)")
        }
    }

    func testCrossMonthExceptionsAndUncoveredYears() {
        XCTAssertEqual(ChinaHolidaySchedule.annotation(for: "2027-01-31")?.name(in: .simplifiedChinese), "春节")
        XCTAssertEqual(ChinaHolidaySchedule.annotation(for: "2027-02-14")?.isWorkday, true)
        XCTAssertEqual(ChinaHolidaySchedule.annotation(for: "2027-10-07")?.isWorkday, false)
        XCTAssertNil(ChinaHolidaySchedule.annotation(for: "2027-10-08"))
        XCTAssertEqual(ChinaHolidaySchedule.annotation(for: "2025-06-01")?.name(in: .english), "Dragon Boat Festival")
        XCTAssertNil(ChinaHolidaySchedule.annotation(for: "2026-12-06"), "An ordinary weekend is not a national holiday")
        XCTAssertFalse(ChinaHolidaySchedule.covers(2028))
        XCTAssertNil(ChinaHolidaySchedule.annotation(for: "2028-01-01"))
    }
}
