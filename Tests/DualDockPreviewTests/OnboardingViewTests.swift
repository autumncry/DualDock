import AppKit
import DualDockCore
import SwiftUI
import XCTest
@testable import DualDock

@MainActor
final class OnboardingViewTests: XCTestCase {
    func testAllThreePagesFitAndFinishInBothLanguages() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AppStore(directory: directory, runningAppsProvider: { [] },
                             permissionsProvider: { (false, false) }, managesSystemDock: false)
        defer { store.stopBackgroundServices() }
        for language in [AppLanguage.simplifiedChinese, .english] {
            var finished = 0
            let view = OnboardingView(store: store, openSettings: { _ in }, onFinish: { finished += 1 })
                .environment(\.dualDockLanguage, language)
                .environment(\.colorScheme, language == .english ? .light : .dark)
                .background(Color(nsColor: .windowBackgroundColor))
            let size = NSSize(width: 600, height: 460)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: language == .english ? .aqua : .darkAqua)
            window.contentView = host
            let left = NSScreen.screens.map(\.frame.minX).min() ?? 0
            window.setFrameOrigin(NSPoint(x: left - 1000, y: 60))
            window.orderBack(nil)
            host.layoutSubtreeIfNeeded()

            // Only send events to the fixture's own offscreen window.
            func pressFooter(at x: CGFloat) throws {
                func event(_ type: NSEvent.EventType) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 25), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                }
                NSApp.postEvent(try event(.leftMouseUp), atStart: true)
                window.sendEvent(try event(.leftMouseDown))
                if let release = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) {
                    window.sendEvent(release)
                }
            }
            func capture(_ page: Int) async throws {
                try await Task.sleep(for: .milliseconds(70))
                if let folder = ProcessInfo.processInfo.environment["DUALDOCK_ONBOARDING_EVIDENCE"] {
                    let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(language.rawValue)-\(page).png"))
                }
            }
            try await capture(1)
            try pressFooter(at: 545)
            try await capture(2)
            try pressFooter(at: 545)
            try await capture(3)
            XCTAssertEqual(finished, 0)
            try pressFooter(at: 545)
            XCTAssertEqual(finished, 1)
            try pressFooter(at: 54)
            XCTAssertEqual(finished, 2)
        }
    }
}
