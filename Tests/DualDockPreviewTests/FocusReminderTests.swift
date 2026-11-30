import AppKit
import XCTest
@testable import DualDock

@MainActor
final class FocusReminderTests: XCTestCase {
    private func directory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testWakeAndRepeatedDeadlineChecksRaiseOneReminderOnTheStartingDisplay() throws {
        var now = Date(timeIntervalSinceReferenceDate: 50_000)
        let model = LocalToolMetrics(directory: try directory(), now: { now })
        defer { model.stop() }
        var changes: [Bool] = []
        let subscription = model.focusReminderPublisher.sink { changes.append($0) }
        defer { subscription.cancel() }
        model.setFocusDuration(minutes: 1)
        model.toggleFocus(on: "external")
        now.addTimeInterval(15)
        model.toggleFocus(on: "builtin")
        now.addTimeInterval(500)
        model.synchronizeFocusDeadline()
        XCTAssertEqual(model.focusPhase, .paused)
        XCTAssertFalse(model.focusReminderPending)
        model.toggleFocus(on: "builtin")
        XCTAssertEqual(model.focusDisplayID, "external")
        now.addTimeInterval(46)
        model.synchronizeFocusDeadline()
        model.synchronizeFocusDeadline()
        XCTAssertEqual(model.focusPhase, .completed)
        XCTAssertEqual(changes, [false, true])
        XCTAssertEqual(model.focusDisplayID, "external")
        model.endFocus()
        model.synchronizeFocusDeadline()
        XCTAssertEqual(changes, [false, true, false])
        XCTAssertNil(model.focusEndsAt)
    }

    func testPendingCompletionSurvivesRelaunchUntilAcknowledgedButOldFinishedTimersStayQuiet() throws {
        let folder = try directory()
        let file = folder.appendingPathComponent("focus-timer.json")
        try Data(#"{"duration":300,"remaining":0}"#.utf8).write(to: file)
        var now = Date(timeIntervalSinceReferenceDate: 160_000)
        let old = LocalToolMetrics(directory: folder, now: { now })
        XCTAssertEqual(old.focusPhase, .completed)
        XCTAssertFalse(old.focusReminderPending)
        old.setFocusDuration(minutes: 1)
        old.toggleFocus(on: "external")
        old.stop()

        now.addTimeInterval(120)
        let missed = LocalToolMetrics(directory: folder, now: { now })
        XCTAssertTrue(missed.focusReminderPending)
        XCTAssertEqual(missed.focusDisplayID, "external")
        XCTAssertNil(missed.focusEndsAt)
        missed.stop()
        let pending = LocalToolMetrics(directory: folder, now: { now })
        XCTAssertTrue(pending.focusReminderPending)
        pending.endFocus()
        pending.stop()
        let checked = LocalToolMetrics(directory: folder, now: { now })
        defer { checked.stop() }
        XCTAssertFalse(checked.focusReminderPending)
        XCTAssertEqual(checked.focusPhase, .ready)
    }

    private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Expected focus reminder state was not reached", file: file, line: line)
    }

    private func click(_ panel: NSWindow, at point: NSPoint) throws {
        func event(_ kind: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        NSApp.sendEvent(try event(.leftMouseDown))
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: .now,
                                         inMode: .default, dequeue: true) { NSApp.sendEvent(release) }
    }

    func testRealExpiryShowsOnePersistentPanelAndPanelActionsAcknowledgeOrRestart() async throws {
        _ = NSApplication.shared
        let folder = try directory()
        let saved: [String: Any] = ["duration": 300.0, "remaining": 1.0,
            "end": Date().addingTimeInterval(0.35).timeIntervalSinceReferenceDate, "displayID": "external"]
        try JSONSerialization.data(withJSONObject: saved).write(to: folder.appendingPathComponent("focus-timer.json"))
        let outsideX = (NSScreen.screens.map(\.frame.minX).min() ?? 0) - 4000
        let workspace = NSRect(x: outsideX, y: 0, width: 1200, height: 800)
        let placement = FocusReminderController.Placement(displayID: "external",
            card: NSRect(x: outsideX + 420, y: 10, width: 86, height: 48),
            dock: NSRect(x: outsideX + 250, y: 4, width: 700, height: 60), edge: .bottom, visibleScreen: workspace)
        var origins: [String?] = []
        var rings = 0
        var silences = 0
        let ring = FocusReminderController.Ring(play: { rings += 1 }, stop: { silences += 1 })
        let model = LocalToolMetrics(directory: folder)
        let controller = FocusReminderController(metrics: model, placement: { origins.append($0); return placement }, ring: ring)
        defer { controller.stop(); model.stop() }

        try await eventually { controller.panel?.isVisible == true && rings == 1 }
        let panel = try XCTUnwrap(controller.panel)
        XCTAssertEqual(origins.compactMap { $0 }.first, "external")
        XCTAssertTrue(model.focusReminderPending)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertGreaterThanOrEqual(panel.frame.minY, placement.dock.maxY)
        model.synchronizeFocusDeadline()
        XCTAssertEqual(rings, 1)

        let other = NSWindow(contentRect: .init(x: outsideX + 50, y: 300, width: 100, height: 50),
                             styleMask: .borderless, backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        other.orderBack(nil)
        defer { other.close() }
        try click(other, at: NSPoint(x: 20, y: 20))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(controller.panel === panel && panel.isVisible)
        XCTAssertTrue(model.focusReminderPending)

        // Stop the app without acknowledging the reminder, just as on quit.
        controller.stop()
        model.stop()
        let restored = LocalToolMetrics(directory: folder)
        let reopened = FocusReminderController(metrics: restored, placement: { _ in placement }, ring: ring)
        defer { reopened.stop(); restored.stop() }
        try await eventually { reopened.panel?.isVisible == true }
        XCTAssertEqual(rings, 1, "Restoring an unacknowledged reminder rang a second time")
        try click(try XCTUnwrap(reopened.panel), at: NSPoint(x: 38, y: 25))
        try await eventually { !restored.focusReminderPending && reopened.panel == nil }
        XCTAssertEqual(restored.focusPhase, .ready)
        XCTAssertGreaterThan(silences, 0)
        let acknowledged = LocalToolMetrics(directory: folder)
        XCTAssertFalse(acknowledged.focusReminderPending)
        acknowledged.stop()

        restored.toggleFocus(on: "external")
        restored.adjustFocus(byMinutes: -5)
        try await eventually { reopened.panel?.isVisible == true && rings == 2 }
        try click(try XCTUnwrap(reopened.panel), at: NSPoint(x: 100, y: 25))
        try await eventually { restored.focusPhase == .running && reopened.panel == nil }
        XCTAssertEqual(restored.focusDuration, 300)
        XCTAssertEqual(restored.focusDisplayID, "external")
        XCTAssertGreaterThan(restored.focusRemaining, 295)
        XCTAssertFalse(restored.focusReminderPending)
    }
}
