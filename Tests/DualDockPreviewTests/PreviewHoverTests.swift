import AppKit
import XCTest
@testable import DualDock

@MainActor
final class PreviewHoverTests: XCTestCase {
    func testPointerHighlightsOnlyItsClickableCardAndCloseIsSeparate() throws {
        _ = NSApplication.shared
        let panel = NSPanel(contentRect: NSRect(x: -8000, y: -8000, width: 404, height: 140),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let row = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
        panel.contentView = row
        defer { panel.close() }
        let a = WindowPreviewCardView(title: "First", image: NSImage(size: NSSize(width: 220, height: 100)), canClose: true)
        let b = WindowPreviewCardView(title: "Second", image: NSImage(size: NSSize(width: 90, height: 160)), canClose: true)
        b.frame.origin.x = 202
        row.addSubview(a)
        row.addSubview(b)
        panel.orderBack(nil)
        row.layoutSubtreeIfNeeded()
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.enterExitEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
        }
        let first = a.convert(NSPoint(x: a.bounds.midX, y: a.bounds.midY), to: nil)
        a.mouseEntered(with: try event(.mouseEntered, at: first))
        XCTAssertTrue(a.showsHoverBorder)
        XCTAssertFalse(b.showsHoverBorder)
        let second = b.convert(NSPoint(x: b.titleLabel.frame.midX, y: b.titleLabel.frame.midY), to: nil)
        b.mouseEntered(with: try event(.mouseEntered, at: second))
        a.mouseExited(with: try event(.mouseExited, at: second))
        XCTAssertFalse(a.showsHoverBorder)
        XCTAssertTrue(b.showsHoverBorder)
        var activated: [String] = [], closed = 0
        a.onActivate = { activated.append("first") }; b.onActivate = { activated.append("second") }
        b.onClose = { closed += 1 }
        let target = try XCTUnwrap(row.hitTest(second) as? NSButton)
        XCTAssertTrue(target === b.thumbnailButton, "Hovering the title must identify the same click target")
        target.performClick(nil)
        XCTAssertEqual(activated, ["second"])
        let cross = b.convert(NSPoint(x: b.closeButton.frame.midX, y: b.closeButton.frame.midY), to: row)
        let close = try XCTUnwrap(row.hitTest(cross) as? NSButton)
        XCTAssertTrue(close === b.closeButton)
        close.performClick(nil)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(activated, ["second"])
        b.mouseExited(with: try event(.mouseExited, at: NSPoint(x: 198, y: 50)))
        XCTAssertFalse(b.showsHoverBorder, "The gap between thumbnails must not highlight either window")
    }
}
