import AppKit
import QuartzCore
import XCTest
import DualDockCore
@testable import DualDock

@MainActor
final class ShelfTransitionViewTests: XCTestCase {
    func testNativePageLayersUseTheSavedStyleAndReverseFromTheDisplayedPage() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var config = DockConfiguration()
        config.showBadges = false
        config.hideSystemDock = false
        try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("configuration.json"))
        let store = AppStore(directory: directory, runningAppsProvider: { [] },
                             permissionsProvider: { (false, false) }, managesSystemDock: false)
        defer { store.stopBackgroundServices() }

        let strip = DockStripView()
        let tools = NSView()
        var presentation = store.presentation(for: nil)
        presentation.style.barThickness = 66
        presentation.style.iconSize = 40
        presentation.style.magnificationScale = 1
        let entry = DockEntry(name: "Fixture", apps: [
            AppReference(id: "fixture.app", name: "Fixture", path: "/System/Applications/Notes.app")
        ])
        strip.installTools(DockShelfSurface(view: tools, update: { _, _ in }), initialPage: .apps)
        _ = strip.populate(entries: [entry], store: store, maxWidth: 600, presentation: presentation) { _ in }
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: strip.frame.size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = strip
        let left = NSScreen.screens.map(\.frame.minX).min() ?? 0
        window.setFrameOrigin(CGPoint(x: left - strip.frame.width - 400, y: 40))
        window.orderBack(nil)
        defer { window.close() }
        strip.layoutSubtreeIfNeeded()

        var committed: [DockShelfPage] = []
        strip.onPageChanged = { committed.append($0) }
        for style in DockPageTransition.allCases {
            store.update { $0.pageTransition = style }
            committed.removeAll()
            strip.setShelfPage(.tools)
            XCTAssertEqual(committed, [.tools])
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if style == .instant || reduced {
                XCTAssertNil(tools.layer?.animation(forKey: "dualdock.page"))
                XCTAssertFalse(tools.isHidden)
            } else {
                let group = try XCTUnwrap(strip.scroll.layer?.animation(forKey: "dualdock.page") as? CAAnimationGroup)
                let tracks = try XCTUnwrap(group.animations as? [CABasicAnimation])
                XCTAssertEqual(tracks.contains { $0.keyPath == "transform" }, style != .crossfade)
                XCTAssertEqual(tracks.contains { $0.keyPath == "opacity" }, style != .slide)
                XCTAssertEqual(group.duration, style.duration(remaining: 1), accuracy: 0.001)
                CATransaction.flush()
                try await Task.sleep(for: .milliseconds(55))
                strip.setShelfPage(.apps)
                let reverse = try XCTUnwrap(strip.scroll.layer?.animation(forKey: "dualdock.page") as? CAAnimationGroup)
                XCTAssertGreaterThan(reverse.duration, 0.03)
                XCTAssertLessThan(reverse.duration, group.duration, "Reversal started at the destination instead of the visible fraction")
                let incoming = try XCTUnwrap((reverse.animations as? [CABasicAnimation])?.first)
                if incoming.keyPath == "opacity" {
                    let opacity = try XCTUnwrap((incoming.fromValue as? NSNumber)?.doubleValue)
                    XCTAssertTrue((0.001..<0.999).contains(opacity))
                } else {
                    let transform = try XCTUnwrap(incoming.fromValue as? NSValue).caTransform3DValue
                    XCTAssertGreaterThan(transform.m42, 0)
                    XCTAssertLessThan(transform.m42, strip.backdropFrame.height)
                }
            }
            strip.setShelfPage(.apps, animated: false)
            XCTAssertEqual(committed, [.tools, .apps])
            XCTAssertTrue(tools.isHidden)
            XCTAssertFalse(strip.scroll.isHidden)
            for layer in [tools.layer, strip.scroll.layer] {
                XCTAssertNil(layer?.animation(forKey: "dualdock.page"))
                XCTAssertEqual(layer?.opacity, 1)
                XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(layer).transform))
            }
        }

        var timing: [String: Double] = [:]
        for style in DockPageTransition.allCases {
            store.update { $0.pageTransition = style }
            let start = CACurrentMediaTime()
            strip.setShelfPage(.tools)
            CATransaction.flush()
            while !strip.scroll.isHidden && CACurrentMediaTime() - start < 3 {
                try await Task.sleep(for: .milliseconds(8))
            }
            let elapsed = CACurrentMediaTime() - start
            timing[style.rawValue] = elapsed
            XCTAssertTrue(strip.scroll.isHidden, "Animation should settle without another input event")
            XCTAssertFalse(tools.isHidden)
            XCTAssertNil(tools.layer?.animation(forKey: "dualdock.page"))
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                XCTAssertGreaterThanOrEqual(elapsed + 0.03, style.duration(remaining: 1))
            }
            strip.setShelfPage(.apps, animated: false)
        }
        if let path = ProcessInfo.processInfo.environment["DUALDOCK_PAGE_TIMING_OUT"] {
            let json = try JSONSerialization.data(withJSONObject: timing, options: [.prettyPrinted, .sortedKeys])
            try json.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}
