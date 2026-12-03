import AppKit
import SwiftUI
import XCTest
import DualDockCore
@testable import DualDock

@MainActor
final class RunningIndicatorViewTests: XCTestCase {
    private func store() throws -> AppStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let notes = AppReference(id: "fixture.notes", name: "Notes", path: "/System/Applications/Notes.app")
        let calendar = AppReference(id: "fixture.calendar", name: "Calendar", path: "/System/Applications/Calendar.app")
        var config = DockConfiguration()
        config.hideSystemDock = false
        config.showBadges = false
        config.showPreviews = false
        config.customSizing = .visualDefault
        config.entries = [.init(name: "Notes", apps: [notes]), .init(name: "Group", apps: [calendar], isGroup: true)]
        try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("configuration.json"))
        return AppStore(directory: directory, runningAppsProvider: { [notes, calendar] },
                        permissionsProvider: { (false, false) }, managesSystemDock: false)
    }

    func testLiveTilesUpdateWithoutRebuildingTheRowAndTrackOnlyTheirOwnHover() async throws {
        _ = NSApplication.shared
        let store = try store()
        defer { store.stopBackgroundServices() }
        let controller = DisplayCoordinator(store: store, presentsPanels: false)
        defer { controller.stop() }
        let shelf = try XCTUnwrap(controller.docks.values.first?.strip)
        let tile = try XCTUnwrap(shelf.tiles.first)
        let folder = try XCTUnwrap(shelf.tiles.first(where: { $0.entry.isGroup }))
        let bounds = shelf.backdropFrame
        let layer = try XCTUnwrap(tile.layer?.sublayers?.first(where: { $0.name == "dock.indicator" }))
        store.update {
            $0.runningIndicator.shape = .capsule
            $0.runningIndicator.color = .init(red: 0.1, green: 0.75, blue: 0.3)
            $0.runningIndicator.normalSize = 2
            $0.runningIndicator.hoverSize = 8
            $0.runningIndicator.distance = 1
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(shelf.tiles.first === tile)
        XCTAssertEqual(shelf.backdropFrame, bounds)
        let resting = tile.runningIndicatorBounds
        let groupResting = folder.runningIndicatorBounds
        XCTAssertEqual(resting.width, 4, accuracy: 0.01)
        XCTAssertEqual(layer.frame, resting)
        XCTAssertFalse(layer.isHidden)
        let green = try XCTUnwrap(layer.backgroundColor.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.sRGB)?.greenComponent)
        XCTAssertEqual(green, 0.75, accuracy: 0.01)
        tile.setHovered(true)
        XCTAssertEqual(layer.frame, tile.runningIndicatorBounds)
        XCTAssertGreaterThan(tile.runningIndicatorBounds.height, resting.height)
        XCTAssertEqual(folder.runningIndicatorBounds, groupResting)
        tile.setHovered(false)
        folder.setHovered(true)
        XCTAssertEqual(tile.runningIndicatorBounds, resting)
        XCTAssertGreaterThan(folder.runningIndicatorBounds.height, groupResting.height)
        store.update { $0.runningIndicator = .init() }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(layer.frame.width, layer.frame.height)
        XCTAssertEqual(layer.cornerRadius, layer.frame.width / 2)
        XCTAssertEqual(shelf.backdropFrame, bounds)
        XCTAssertTrue(shelf.tiles.first === tile)
    }

    func testExpandedControlsAndVirtualPreviewRenderInBothModes() async throws {
        _ = NSApplication.shared
        let store = try store()
        defer { store.stopBackgroundServices() }
        for adaptive in [false, true] {
            store.setAdaptiveSizing(adaptive)
            store.update {
                $0.runningIndicator.shape = .capsule
                $0.runningIndicator.color = .init(red: 0.15, green: 0.8, blue: 0.55)
                $0.runningIndicator.normalSize = 4
                $0.runningIndicator.hoverSize = 8
                $0.runningIndicator.distance = 2
            }
            let language: AppLanguage = adaptive ? .english : .simplifiedChinese
            let content = AppearanceSettingsView(store: store, selectedDisplayID: .constant(store.displays.first?.id),
                                                 indicatorsInitially: true, showsScope: false)
                .padding(18).frame(width: 650)
                .environment(\.dualDockLanguage, language)
                .environment(\.colorScheme, adaptive ? .light : .dark)
                .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingController(rootView: content)
            let size = host.sizeThatFits(in: CGSize(width: 650, height: 1600))
            let frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            defer { window.close() }
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: adaptive ? .aqua : .darkAqua)
            window.contentView = host.view
            let offscreen = NSScreen.screens.map(\.frame.minX).min() ?? 0
            window.setFrameOrigin(.init(x: offscreen - frame.width - 1000, y: 0))
            window.orderBack(nil)
            host.view.frame = frame
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertGreaterThan(size.height, 340)
            func canvas(_ id: String, in view: NSView) -> NSView? {
                if view.identifier?.rawValue == id { return view }
                return view.subviews.lazy.compactMap { canvas(id, in: $0) }.first
            }
            let layout = try XCTUnwrap(canvas("DualDock.Settings.SampleCanvas", in: host.view))
            let resting = try XCTUnwrap(canvas("DualDock.Settings.Indicator.RestingCanvas", in: host.view))
            let hovered = try XCTUnwrap(canvas("DualDock.Settings.Indicator.HoveredCanvas", in: host.view))

            // Capture the native hosting window, including its composited AppKit children.
            func snapshot() throws -> NSBitmapImageRep {
                let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: frame))
                host.view.cacheDisplay(in: frame, to: bitmap)
                return bitmap
            }

            func markPixels(in view: NSView, from shot: NSBitmapImageRep) throws -> Set<Int> {
                let image = try XCTUnwrap(shot.cgImage)
                let rect = host.view.convert(view.bounds, from: view)
                let scale = CGFloat(image.width) / frame.width
                let y = host.view.isFlipped ? rect.minY : frame.height - rect.maxY
                let crop = CGRect(x: rect.minX * scale, y: y * scale,
                                  width: rect.width * scale, height: rect.height * scale).integral
                let sample = try XCTUnwrap(image.cropping(to: crop))
                var bytes = [UInt8](repeating: 0, count: sample.width * sample.height * 4)
                try bytes.withUnsafeMutableBytes { buffer in
                    let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: sample.width, height: sample.height,
                        bitsPerComponent: 8, bytesPerRow: sample.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.draw(sample, in: CGRect(x: 0, y: 0, width: sample.width, height: sample.height))
                }
                var result = Set<Int>()
                for i in stride(from: 0, to: bytes.count, by: 4) {
                    if (30...46).contains(bytes[i]) && (196...212).contains(bytes[i+1]) && (132...148).contains(bytes[i+2]) {
                        result.insert(i / 4)
                    }
                }
                return result
            }

            func updateStyle(_ change: (inout DockIndicatorAppearance) -> Void) async throws -> NSBitmapImageRep {
                store.update { change(&$0.runningIndicator) }
                try await Task.sleep(for: .milliseconds(60))
                return try snapshot()
            }

            let initial = try snapshot()
            let restingMark = try markPixels(in: resting, from: initial)
            let hoveredMark = try markPixels(in: hovered, from: initial)
            XCTAssertGreaterThan(restingMark.count, 0)
            XCTAssertGreaterThan(hoveredMark.count, restingMark.count)
            XCTAssertTrue(try markPixels(in: layout, from: initial).isEmpty)
            if let path = ProcessInfo.processInfo.environment["DUALDOCK_INDICATOR_EVIDENCE"] {
                let url = URL(fileURLWithPath: path).appendingPathComponent(adaptive ? "adaptive-en.png" : "custom-zh.png")
                try XCTUnwrap(initial.representation(using: .png, properties: [:])).write(to: url)
            }

            let largerResting = try await updateStyle { $0.normalSize = 9 }
            let expandedRestingMark = try markPixels(in: resting, from: largerResting)
            XCTAssertGreaterThan(expandedRestingMark.count, restingMark.count)
            XCTAssertEqual(try markPixels(in: hovered, from: largerResting), hoveredMark)

            let smallerHover = try await updateStyle { $0.hoverSize = 3 }
            XCTAssertLessThan(try markPixels(in: hovered, from: smallerHover).count, hoveredMark.count)
            XCTAssertEqual(try markPixels(in: resting, from: smallerHover), expandedRestingMark)

            let spaced = try await updateStyle { $0.distance = 8 }
            XCTAssertNotEqual(try markPixels(in: resting, from: spaced), expandedRestingMark)
            XCTAssertNotEqual(try markPixels(in: hovered, from: spaced), try markPixels(in: hovered, from: smallerHover))
            XCTAssertTrue(try markPixels(in: layout, from: spaced).isEmpty)

            let square = try await updateStyle { $0.shape = .square }
            XCTAssertLessThan(try markPixels(in: resting, from: square).count, try markPixels(in: resting, from: spaced).count)
            // Press the actual reset at the trailing edge of the expanded section.
            let reset = NSPoint(x: frame.width - 85, y: 33)
            func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: reset, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
            }
            NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
            window.sendEvent(try mouse(.leftMouseDown))
            if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) {
                window.sendEvent(up)
            }
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(store.configuration.runningIndicator, DockIndicatorAppearance())
            XCTAssertEqual(store.configuration.adaptiveSizing, adaptive)
            let standard = try snapshot()
            XCTAssertTrue(try markPixels(in: resting, from: standard).isEmpty)
            XCTAssertTrue(try markPixels(in: hovered, from: standard).isEmpty)
        }
    }
}
