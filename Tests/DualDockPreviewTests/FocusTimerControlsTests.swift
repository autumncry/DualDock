import AppKit
import SwiftUI
import XCTest
@testable import DualDock

@MainActor
final class FocusTimerControlsTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testPausingImmediatelyPersistsAndDurationChangesCannotDiscardSession() throws {
        let dir = try directory()
        var now = Date(timeIntervalSince1970: 1_000_000)
        let timer = LocalToolMetrics(directory: dir, now: { now })
        timer.setFocusDuration(minutes: 37)
        timer.toggleFocus()
        timer.setFocusDuration(minutes: 60)
        XCTAssertEqual(timer.focusDuration, 37 * 60)
        timer.toggleFocus()
        XCTAssertEqual(timer.focusPhase, .paused)
        XCTAssertEqual(timer.focusRemaining, timer.focusDuration)
        timer.stop()

        let restored = LocalToolMetrics(directory: dir, now: { now })
        defer { restored.stop() }
        XCTAssertEqual(restored.focusPhase, .paused)
        restored.setFocusDuration(minutes: 45)
        XCTAssertEqual(restored.focusDuration, 37 * 60)
        restored.toggleFocus()
        now = now.addingTimeInterval(45)
        restored.toggleFocus()
        XCTAssertEqual(restored.focusRemaining, 37 * 60 - 45)
        restored.endFocus()
        XCTAssertEqual(restored.focusPhase, .ready)
        XCTAssertEqual(restored.focusRemaining, 37 * 60)
        restored.setFocusDuration(minutes: 181)
        XCTAssertEqual(restored.focusDuration, 37 * 60)
        restored.setFocusDuration(minutes: 1)
        XCTAssertEqual(restored.focusDuration, 60)
        restored.setFocusDuration(minutes: 180)
        XCTAssertEqual(restored.focusDuration, 10_800)
    }

    func testOldPausedFileNeedsNoNewStateFlag() throws {
        let dir = try directory()
        try Data(#"{"duration":1500,"remaining":971}"#.utf8).write(to: dir.appendingPathComponent("focus-timer.json"))
        let model = LocalToolMetrics(directory: dir)
        defer { model.stop() }
        XCTAssertEqual(model.focusPhase, .paused)
        model.setFocusDuration(minutes: 5)
        XCTAssertEqual(model.focusRemaining, 971)
    }

    private func until(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<120 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The native timer controls did not reach their expected state", file: file, line: line)
    }

    private func click(_ panel: NSWindow, x: CGFloat, y: CGFloat) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        panel.sendEvent(try event(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) {
            panel.sendEvent(up)
        }
    }

    func testRealCardOpensWithoutStartingAndPanelEditsStartsPausesResumesAndEnds() async throws {
        _ = NSApplication.shared
        let dir = try directory()
        let clock = Date()
        let timer = LocalToolMetrics(directory: dir, now: { clock })
        defer { timer.stop() }
        let rect = CGRect(x: (NSScreen.screens.map(\.frame.minX).min() ?? 0) - 3000,
                          y: 100, width: 142, height: 48)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let card = LocalToolCardView(kind: .focusTimer, metrics: timer, span: 2, horizontal: true,
                                     visible: true, onDetailChange: { _ in })
            .environment(\.dualDockLanguage, .simplifiedChinese)
        panel.contentView = NSHostingView(rootView: card)
        panel.orderBack(nil)
        defer { panel.close() }
        panel.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        try click(panel, x: 70, y: 22)
        func detail() -> DockToolDetailPanel? { panel.childWindows?.compactMap { $0 as? DockToolDetailPanel }.first }
        try await until { detail()?.isVisible == true }
        let opened = try XCTUnwrap(detail())
        XCTAssertEqual(timer.focusPhase, .ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("focus-timer.json").path))
        func editableField(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(editableField).first
        }
        let surface = try XCTUnwrap(opened.contentView)
        let input = try XCTUnwrap(editableField(surface))
        let center = input.convert(CGPoint(x: input.bounds.midX, y: input.bounds.midY), to: nil)
        let presetY = center.y + 36
        let adjustY = opened.frame.height - 64
        let presets = [5, 10, 20, 25, 45]
        for (index, minutes) in presets.enumerated() {
            let x = 16 + (CGFloat(index) + 0.5) * (surface.bounds.width - 32) / CGFloat(presets.count)
            try click(opened, x: x, y: presetY)
            try await until { timer.focusDuration == TimeInterval(minutes * 60) }
            XCTAssertEqual(timer.focusPhase, .ready, "Picking a preset must not start a session")
        }
        try click(opened, x: opened.frame.width - 40, y: adjustY)
        try await until { timer.focusDuration == 50 * 60 }
        try click(opened, x: opened.frame.width - 94, y: adjustY)
        try await until { timer.focusDuration == 45 * 60 }

        try click(opened, x: center.x, y: center.y)
        let editor = try XCTUnwrap(opened.firstResponder as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("37", replacementRange: editor.selectedRange())
        try await until { timer.focusDuration == 37 * 60 }
        if let path = ProcessInfo.processInfo.environment["DUALDOCK_FOCUS_RENDER_DIR"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let host = NSHostingController(rootView: FocusTimerDetail(metrics: timer)
                .environment(\.dualDockLanguage, .simplifiedChinese).background(Color(nsColor: .windowBackgroundColor)))
            let measured = host.sizeThatFits(in: CGSize(width: 400, height: 400))
            host.view.frame = CGRect(origin: .zero, size: measured)
            host.view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("focus-settings.png"))
        }

        try click(opened, x: 39, y: 25)
        try await until { timer.focusPhase == .running }
        try await until { !input.isEnabled || !input.isEditable || input.window == nil }
        opened.cancelOperation(nil)
        try await until { detail() == nil }
        try click(panel, x: 70, y: 22)
        try await until { detail()?.isVisible == true }
        let again = try XCTUnwrap(detail())
        XCTAssertEqual(timer.focusPhase, .running, "Reopening a running timer must not pause it")
        try click(again, x: again.frame.width - 40, y: adjustY)
        try await until { timer.focusEndsAt == clock.addingTimeInterval(42 * 60) }
        XCTAssertEqual(timer.focusDuration, 37 * 60, "Extending a live session must preserve the next duration")
        try click(again, x: 39, y: 25)
        try await until { timer.focusPhase == .paused }
        try click(again, x: again.frame.width - 94, y: adjustY)
        try await until { timer.focusRemaining == 37 * 60 }
        XCTAssertEqual(timer.focusPhase, .paused)
        try click(again, x: 39, y: 25)
        try await until { timer.focusPhase == .running }
        try click(again, x: 91, y: 25)
        try await until { timer.focusPhase == .ready }
        XCTAssertEqual(timer.focusRemaining, 37 * 60)
        again.cancelOperation(nil)
    }
}
