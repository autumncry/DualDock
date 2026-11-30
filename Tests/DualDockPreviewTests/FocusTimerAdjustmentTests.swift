import XCTest
@testable import DualDock

@MainActor
final class FocusTimerAdjustmentTests: XCTestCase {
    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testReadyAdjustmentsRespectBoundsWithoutStarting() {
        let timer = LocalToolMetrics(directory: directory())
        defer { timer.stop() }
        timer.setFocusDuration(minutes: 4)
        timer.adjustFocus(byMinutes: -5)
        XCTAssertEqual(timer.focusDuration, 60)
        XCTAssertFalse(timer.canAdjustFocus(byMinutes: -5))
        timer.setFocusDuration(minutes: 178)
        timer.adjustFocus(byMinutes: 5)
        XCTAssertEqual(timer.focusRemaining, 180 * 60)
        XCTAssertFalse(timer.canAdjustFocus(byMinutes: 5))
        XCTAssertTrue(timer.canAdjustFocus(byMinutes: -5))
        XCTAssertEqual(timer.focusPhase, .ready)
        XCTAssertNil(timer.focusEndsAt)
    }

    func testExtendedSessionKeepsActualRemainingAcrossPauseAndRelaunch() {
        let folder = directory()
        var now = Date(timeIntervalSinceReferenceDate: 1000)
        let timer = LocalToolMetrics(directory: folder, now: { now })
        timer.setFocusDuration(minutes: 5)
        timer.toggleFocus()
        now.addTimeInterval(42.5)
        timer.adjustFocus(byMinutes: 5)
        XCTAssertEqual(timer.focusDuration, 300)
        XCTAssertEqual(timer.focusEndsAt, now.addingTimeInterval(557.5))
        timer.stop()

        now.addTimeInterval(3)
        let running = LocalToolMetrics(directory: folder, now: { now })
        XCTAssertEqual(running.focusRemaining, 554.5)
        running.toggleFocus()
        XCTAssertEqual(running.focusPhase, .paused)
        running.adjustFocus(byMinutes: 5)
        XCTAssertEqual(running.focusRemaining, 854.5)
        XCTAssertNil(running.focusEndsAt)
        running.stop()

        now.addTimeInterval(600)
        let paused = LocalToolMetrics(directory: folder, now: { now })
        defer { paused.stop() }
        XCTAssertEqual(paused.focusPhase, .paused)
        XCTAssertEqual(paused.focusRemaining, 854.5)
        paused.adjustFocus(byMinutes: -5)
        paused.toggleFocus()
        XCTAssertEqual(paused.focusEndsAt, now.addingTimeInterval(554.5))
        paused.endFocus()
        XCTAssertEqual(paused.focusRemaining, 300)
    }

    func testActiveBoundsAndSelectingSamePresetAfterCompletion() {
        let timer = LocalToolMetrics(directory: directory(), now: { Date(timeIntervalSinceReferenceDate: 1000) })
        defer { timer.stop() }
        timer.setFocusDuration(minutes: 178)
        timer.toggleFocus()
        timer.adjustFocus(byMinutes: 5)
        XCTAssertEqual(timer.focusRemaining, 180 * 60)
        XCTAssertFalse(timer.canAdjustFocus(byMinutes: 5))
        timer.toggleFocus()
        XCTAssertFalse(timer.canAdjustFocus(byMinutes: 5))
        timer.endFocus()

        timer.setFocusDuration(minutes: 5)
        for pause in [false, true] {
            timer.toggleFocus()
            if pause { timer.toggleFocus() }
            timer.adjustFocus(byMinutes: -5)
            XCTAssertNil(timer.focusEndsAt)
            XCTAssertEqual(timer.focusRemaining, 0)
            XCTAssertEqual(timer.focusPhase, .completed)
            timer.setFocusDuration(minutes: 5)
            XCTAssertEqual(timer.focusPhase, .ready)
            XCTAssertEqual(timer.focusRemaining, 300)
        }
    }

    func testAdjustmentAfterDeadlineSetsNextDurationWithoutRevivingExpiredSession() {
        var now = Date(timeIntervalSinceReferenceDate: 1000)
        let timer = LocalToolMetrics(directory: directory(), now: { now })
        defer { timer.stop() }
        timer.setFocusDuration(minutes: 10)
        timer.toggleFocus()
        now.addTimeInterval(601)
        timer.adjustFocus(byMinutes: 5)
        XCTAssertEqual(timer.focusPhase, .ready)
        XCTAssertEqual(timer.focusRemaining, 15 * 60)
        XCTAssertNil(timer.focusEndsAt)
    }
}
