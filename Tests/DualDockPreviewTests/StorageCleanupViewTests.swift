import AppKit
import SwiftUI
import XCTest
@testable import DualDock

@MainActor
final class StorageCleanupViewTests: XCTestCase {
    private func click(_ window: NSWindow, x: CGFloat, y: CGFloat) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) {
            window.sendEvent(up)
        }
    }

    private func wait(_ ready: () -> Bool) async throws {
        for _ in 0..<100 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The native window did not reach the expected state")
    }

    func testDiskDetailOpensCleanerAndCancellingPickerKeepsTrashDisabled() async throws {
        _ = NSApplication.shared
        let foreground = NSWorkspace.shared.frontmostApplication
        defer { foreground?.activate() }
        let host = NSHostingView(rootView: StorageStatusDetail(free: 128_000_000, total: 512_000_000)
            .environment(\.dualDockLanguage, .english))
        let window = NSWindow(contentRect: CGRect(x: -2600, y: 40, width: 300, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        let actual = host.fittingSize
        host.sizingOptions = []
        window.setContentSize(actual)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(90))
        try click(window, x: 69, y: 22)
        func cleanup() -> NSWindow? {
            NSApp.windows.first { $0.isVisible && ($0.title == "Disk Cleanup" || $0.title == "磁盘清理") }
        }
        try await wait { cleanup() != nil }
        let panel = try XCTUnwrap(cleanup())
        defer { panel.close() }
        let content = try XCTUnwrap(panel.contentView)
        XCTAssertEqual(content.bounds.width, 548, accuracy: 2)
        XCTAssertEqual(content.bounds.height, 478, accuracy: 2)
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        try click(panel, x: 476, y: content.bounds.height - 112)
        try await wait { panel.attachedSheet is NSOpenPanel }
        let chooser = try XCTUnwrap(panel.attachedSheet as? NSOpenPanel)
        chooser.cancel(nil)
        try await wait { panel.attachedSheet == nil }
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(try XCTUnwrap(StorageCleanupWindow.shared.session).selected.isEmpty)
        XCTAssertNil(StorageCleanupWindow.shared.session?.preview)
    }

    func testRenderReviewedSampleWithNoUserFiles() async throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let downloads = home.appendingPathComponent("Downloads")
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        for (name, size) in [("Example Toolkit 2.4.pkg", 4096), ("Example Driver 1.2.pkg", 5120)] {
            let url = downloads.appendingPathComponent(name)
            try (Data("xar!".utf8) + Data(repeating: 0, count: size)).write(to: url)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -35 * 86400)], ofItemAtPath: url.path)
        }
        let session = StorageCleanupSession(service: StorageCleanup(home: home) { _ in XCTFail("A preview must not move files") })
        session.scan(downloads, language: .simplifiedChinese)
        try await wait { !session.busy }
        XCTAssertEqual(session.selected.count, 2)
        let reviewed = StorageCleanupView(session: session, language: .simplifiedChinese, chooseFolder: {})
        XCTAssertEqual(reviewed.selectAllLabel, "全选（2 项）")
        XCTAssertTrue(reviewed.selectionLabel.hasPrefix("已选 2 项 · "))
        let view = reviewed.background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: -2600, y: 40, width: 548, height: 478),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.sizingOptions = []
        window.setContentSize(CGSize(width: 548, height: 478))
        try await Task.sleep(for: .milliseconds(80))
        if let folder = ProcessInfo.processInfo.environment["DUALDOCK_CLEANUP_EVIDENCE"] {
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to:
                URL(fileURLWithPath: folder).appendingPathComponent("storage-cleanup.png"))
        }
    }
}
