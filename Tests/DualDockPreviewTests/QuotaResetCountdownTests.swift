import XCTest
@testable import DualDock

final class QuotaResetCountdownTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 0)

    func testFullDurationAndCompactVariants() throws {
        let value = try XCTUnwrap(QuotaResetCountdown(reset: now.addingTimeInterval(6 * 86400 + 8 * 3600 + 18 * 60), now: now))
        XCTAssertEqual(value.compact, "6d8h18m")
        XCTAssertEqual(value.leadingUnit, "6d")
        XCTAssertEqual(value.detail(in: .simplifiedChinese), "倒计时：6天8时18分")
        XCTAssertEqual(value.detail(in: .english), "Time remaining: 6d 8h 18m")
        XCTAssertEqual(QuotaResetCountdown(reset: now.addingTimeInterval(3600), now: now)?.compact, "1h0m")
    }

    func testFinalMinuteAndPassedReset() {
        XCTAssertEqual(QuotaResetCountdown(reset: now.addingTimeInterval(0.1), now: now)?.compact, "1m")
        XCTAssertEqual(QuotaResetCountdown(reset: now.addingTimeInterval(60), now: now)?.compact, "1m")
        XCTAssertNil(QuotaResetCountdown(reset: now, now: now))
        XCTAssertNil(QuotaResetCountdown(reset: now.addingTimeInterval(-1), now: now))
    }

    func testAbsoluteResetUsesLocalTimeAndMinutePrecision() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        XCTAssertEqual(QuotaResetCountdown.resetTime(now, in: .simplifiedChinese, timeZone: zone), "1970年1月1日 08:00")
    }
}
