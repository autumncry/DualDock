import AppKit
import QuartzCore
import XCTest
import DualDockCore
@testable import DualDock

private final class ShelfSwipeEvent: NSEvent {
    var contact: NSEvent.Phase = []
    var distance: CGFloat = 0
    var pointer: CGPoint = .zero
    override var type: NSEvent.EventType { .scrollWheel }
    override var hasPreciseScrollingDeltas: Bool { true }
    override var phase: NSEvent.Phase { contact }
    override var momentumPhase: NSEvent.Phase { [] }
    override var scrollingDeltaX: CGFloat { 0 }
    override var scrollingDeltaY: CGFloat { distance }
    override var isDirectionInvertedFromDevice: Bool { false }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
    override var locationInWindow: NSPoint { pointer }
}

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
        try await checkCyclicSwipes(strip: strip, tools: tools, store: store)
    }

    private func checkCyclicSwipes(strip: DockStripView, tools: NSView, store: AppStore) async throws {
        let event = ShelfSwipeEvent()
        let body = strip.backdropFrame
        let distance = DockPageTransition.trackingDistance(thickness: try XCTUnwrap(strip.presentation).style.barThickness)
        event.pointer = strip.convert(NSPoint(x: body.midX, y: body.midY), to: nil)
        func send(_ phase: NSEvent.Phase, _ fraction: CGFloat = 0) {
            event.contact = phase
            event.distance = fraction * distance
            _ = strip.routeShelfScroll(event)
        }
        func layer(_ page: DockShelfPage) throws -> CALayer {
            try XCTUnwrap(page == .apps ? strip.scroll.layer : tools.layer)
        }

        for style in DockPageTransition.allCases {
            store.update { $0.pageTransition = style }
            let motion = style.effective(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            for sign: CGFloat in [1, -1] {
                strip.setShelfPage(.apps, animated: false)
                for start: DockShelfPage in [.apps, .tools] {
                    send(.began)
                    send(.changed, sign * 0.5)
                    if motion != .instant {
                        let outgoing = try layer(start)
                        let incoming = try layer(start.other)
                        let geometry = motion.visual(displacement: sign * 0.5)
                        XCTAssertEqual(outgoing.opacity, geometry.opacity, accuracy: 0.005)
                        XCTAssertEqual(incoming.opacity, geometry.opacity, accuracy: 0.005)
                        XCTAssertEqual(outgoing.transform.m42, geometry.offset * body.height, accuracy: 0.25)
                        XCTAssertEqual(incoming.transform.m42, -geometry.offset * body.height, accuracy: 0.25)
                    }
                    send(.ended)
                    XCTAssertEqual(strip.page, start.other, "A second swipe in the same direction must wrap")
                    strip.setShelfPage(start.other, animated: false)
                }

                // Interrupt a settling slide in either direction. The horizontal
                // Dock's outgoing apps layer must stay on the same physical side.
                guard motion == .slide else { continue }
                send(.began)
                send(.changed, sign * 0.6)
                send(.ended)
                CATransaction.flush()
                try await Task.sleep(for: .milliseconds(25))
                send(.began)
                send(.changed, -sign * 0.09)
                let displayed = try layer(.apps).transform.m42 * sign / body.height
                XCTAssertGreaterThan(displayed, 0.49)
                XCTAssertLessThan(displayed, 0.92)
                send(.changed, -sign * 0.9)
                send(.ended)
                XCTAssertEqual(strip.page, .apps)
                strip.setShelfPage(.apps, animated: false)

                send(.began)
                send(.changed, sign * 0.6)
                send(.ended)
                CATransaction.flush()
                try await Task.sleep(for: .milliseconds(25))
                send(.began)
                send(.changed, sign * 0.09)
                // The incoming tools layer is still approaching its centre;
                // picking it up must not move it to the far edge of the Dock.
                let toolsOffset = try layer(.tools).transform.m42 * sign / body.height
                XCTAssertLessThan(abs(toolsOffset), 0.45)
                send(.changed, sign * 1.5)
                send(.ended)
                XCTAssertEqual(strip.page, .apps, "A fast same-direction regrab did not finish the second swipe")
                strip.setShelfPage(.apps, animated: false)
            }
        }
    }
}
