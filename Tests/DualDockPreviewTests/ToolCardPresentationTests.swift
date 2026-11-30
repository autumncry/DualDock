import AppKit
import DualDockCore
import SwiftUI
import XCTest
@testable import DualDock

@MainActor
final class ToolCardPresentationTests: XCTestCase {
    private final class State: ObservableObject {
        @Published var open = false
        @Published var tall = false
    }

    private struct ResizingDetail: View {
        @ObservedObject var model: State
        var body: some View {
            Text(model.tall ? "Month" : "Week")
                .frame(width: 286, height: model.tall ? 362 : 148)
        }
    }

    private struct Control: View {
        @ObservedObject var model: State
        init(_ state: State) { model = state }
        var body: some View {
            Button("Calendar") { model.open = true }
                .frame(width: 72, height: 38)
                .toolCardPopover(isPresented: $model.open) { ResizingDetail(model: model) }
        }
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<120 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Native tool detail did not reach its expected layout")
    }

    func testResizesWithoutCrossingShelfAndDismissesWithItsSource() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var config = DockConfiguration()
        config.showBadges = false
        config.hideSystemDock = false
        config.entries = [.init(name: "Fixture", apps: [.init(id: "fixture", name: "Fixture", path: "/System/Applications/Notes.app")])]
        try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("configuration.json"))
        let store = AppStore(directory: directory, runningAppsProvider: { [] }, managesSystemDock: false)
        defer { store.stopBackgroundServices() }
        let state = State()
        // Local offscreen origin prevents any interaction with an actual desktop.
        let virtual = CGRect(x: (NSScreen.screens.map(\.frame.minX).min() ?? 0) - 3500, y: 0, width: 1200, height: 800)
        let panel = DockPanel()
        defer { panel.close() }
        var presentation = store.presentation(for: nil)
        presentation.style.barThickness = 85
        presentation.style.iconSize = 48
        presentation.style.magnificationScale = 1
        XCTAssertEqual(presentation.edge, .bottom)
        let strip = DockStripView()
        let host = NSHostingView(rootView: Control(state).environment(\.toolShelfEdge, DockEdge.bottom))
        host.sizingOptions = []
        strip.installTools(DockShelfSurface(view: host, dismissDetails: {
            for case let child as DockToolDetailPanel in panel.childWindows ?? [] { child.onDismiss?() }
        }, update: { _, _ in }), initialPage: .tools)
        _ = strip.populate(entries: config.entries, store: store, maxWidth: virtual.width, presentation: presentation) { _ in }
        panel.contentView = strip
        panel.placeDock(strip, in: virtual, display: false)
        panel.orderBack(nil)
        panel.contentView?.layoutSubtreeIfNeeded()
        state.open = true
        func child() -> DockToolDetailPanel? { panel.childWindows?.compactMap { $0 as? DockToolDetailPanel }.first }
        try await until { child()?.isVisible == true }
        let first = try XCTUnwrap(child())
        let dock = panel.convertToScreen(strip.convert(strip.backdropFrame, to: nil))
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(first.frame) })
        XCTAssertEqual(first.frame.minY, ceil(dock.maxY + 8), accuracy: 1)
        XCTAssertEqual(first.frame.height, 148, accuracy: 1)
        state.tall = true
        try await until { first.frame.height >= 362 }
        XCTAssertIdentical(first, child())
        XCTAssertEqual(first.frame.minY, ceil(dock.maxY + 8), accuracy: 1)
        XCTAssertFalse(first.frame.intersects(dock))
        first.cancelOperation(nil)
        try await until { !state.open && child() == nil }
        state.open = true
        try await until { child()?.isVisible == true }
        strip.setShelfPage(.apps, animated: false)
        try await until { !state.open && child() == nil }
    }
    func testOpenDetailFollowsTheVisibleCardWhileScrolling() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = ToolDataService.Environment(music: { _, _ in .disconnected }, calendar: { _ in .empty },
            conditions: { _ in throw URLError(.notConnectedToInternet) }, cities: { _, _ in [] },
            calendarEvents: { _ in .events([]) })
        let store = DockToolsStore(directory: directory, providerEnvironment: environment)
        defer { store.stop() }
        store.edit { $0.slots = [.init(span: 4, cards: [.init(kind: .calendar)]),
                                 .init(span: 4, cards: [.init(kind: .storage)]),
                                 .init(span: 4, cards: [.init(kind: .battery)])] }
        let display = "scroll-fixture"
        store.setShelfVisible(true, on: display)
        let origin = (NSScreen.screens.map(\.frame.minX).min() ?? 0) - 3000
        let rect = NSRect(x: origin, y: 30, width: 320, height: 62)
        let host = NSHostingView(rootView: DockToolsShelfView(store: store, displayID: display, edge: .bottom, iconSize: 44))
        host.sizingOptions = []
        let parent = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        parent.contentView = host
        parent.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = scrollView(in: child) { return scroll }
            }
            return nil
        }
        let scroll = try XCTUnwrap(scrollView(in: host))
        let clip = scroll.contentView
        let clipOnScreen = parent.convertToScreen(clip.convert(clip.bounds, to: nil))
        // First card: 4 pt shelf inset, 4 × 44 pt slots and three 5 pt gaps.
        let width: CGFloat = 4 * 44 + 3 * 5
        let center = clipOnScreen.minX + 4 + width / 2
        let loc = parent.convertPoint(fromScreen: CGPoint(x: center, y: clipOnScreen.midY))
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: parent.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        parent.sendEvent(try event(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) { parent.sendEvent(up) }
        func detail() -> DockToolDetailPanel? { parent.childWindows?.compactMap { $0 as? DockToolDetailPanel }.first }
        try await until { detail()?.isVisible == true }
        let panel = try XCTUnwrap(detail())
        XCTAssertEqual(panel.frame.midX, center, accuracy: 1)
        clip.scroll(to: NSPoint(x: 60, y: clip.bounds.minY))
        scroll.reflectScrolledClipView(clip)
        // The primary button is inset 5 pt on either side of its tile.
        let rightEdge = clipOnScreen.minX + 4 + width - 5 - clip.bounds.minX
        let visibleCenter = (clipOnScreen.minX + rightEdge) / 2
        try await until { abs(panel.frame.midX - visibleCenter) <= 1 }
        XCTAssertIdentical(detail(), panel)
        clip.scroll(to: NSPoint(x: 230, y: clip.bounds.minY))
        scroll.reflectScrolledClipView(clip)
        try await until { detail() == nil && !store.keepsShelfOpen(on: display) }
    }

    func testRealCalendarAndStorageStayInwardOnAllFourEdges() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var config = DockConfiguration()
        config.showBadges = false
        config.hideSystemDock = false
        config.magnificationEnabled = false
        config.entries = [.init(name: "Fixture", apps: [.init(id: "fixture", name: "Fixture", path: "/System/Applications/Notes.app")])]
        try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("configuration.json"))
        let store = AppStore(directory: directory, runningAppsProvider: { [] }, managesSystemDock: false)
        defer { store.stopBackgroundServices() }
        let data = ToolDataService.Environment(music: { _, _ in .disconnected }, calendar: { _ in .empty },
            conditions: { _ in throw URLError(.notConnectedToInternet) }, cities: { _, _ in [] },
            calendarEvents: { _ in .events([]) })
        let tools = DockToolsStore(directory: directory, providerEnvironment: data)
        defer { tools.stop() }
        tools.edit { $0.slots = [.init(span: 2, cards: [.init(kind: .calendar)]),
                                 .init(span: 2, cards: [.init(kind: .storage)])] }
        let id = "offscreen-fixture"
        tools.setShelfVisible(true, on: id)
        let virtual = CGRect(x: (NSScreen.screens.map(\.frame.minX).min() ?? 0) - 4000,
                             y: 0, width: 1000, height: 800)
        for edge in DockEdge.allCases {
            let parent = DockPanel()
            defer { parent.close() }
            let strip = DockStripView()
            let base = store.presentation(for: nil)
            var style = base.style
            style.barThickness = 68
            style.iconSize = 46
            style.magnificationScale = 1
            let p = DockPresentation(displayID: id, edge: edge, style: style, maximumLength: 320, fixedLength: 300,
                                     resizeMargin: 0, resizeBounds: base.resizeBounds, requestedManualSizing: base.requestedManualSizing,
                                     canResize: false)
            strip.installTools(tools.makeSurface(on: id, presentation: p), initialPage: .tools)
            _ = strip.populate(entries: config.entries, store: store, maxWidth: 320, presentation: p) { _ in }
            parent.contentView = strip
            parent.placeDock(strip, in: virtual, display: false)
            parent.orderBack(nil)
            parent.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            let shelf = parent.convertToScreen(strip.convert(strip.backdropFrame, to: nil))
            let a = edge.isHorizontal ? CGPoint(x: shelf.midX - 52, y: shelf.midY) : CGPoint(x: shelf.midX, y: shelf.midY + 52)
            let b = edge.isHorizontal ? CGPoint(x: shelf.midX + 52, y: shelf.midY) : CGPoint(x: shelf.midX, y: shelf.midY - 52)
            func detail() -> DockToolDetailPanel? { parent.childWindows?.compactMap { $0 as? DockToolDetailPanel }.first }
            func click(_ at: CGPoint) throws {
                let point = parent.convertPoint(fromScreen: at)
                func event(_ type: NSEvent.EventType) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: parent.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                }
                NSApp.postEvent(try event(.leftMouseUp), atStart: true)
                parent.sendEvent(try event(.leftMouseDown))
                if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) { parent.sendEvent(up) }
            }
            try click(a)
            try await until { detail()?.isVisible == true && tools.keepsShelfOpen(on: id) }
            let calendar = try XCTUnwrap(detail())
            XCTAssertEqual(edge.isHorizontal ? calendar.frame.midX : calendar.frame.midY,
                           edge.isHorizontal ? a.x : a.y, accuracy: 3, "Calendar anchor on \(edge)")
            XCTAssertFalse(shelf.intersects(calendar.frame))
            switch edge {
            case .bottom: XCTAssertEqual(calendar.frame.minY, shelf.maxY + 8, accuracy: 1)
            case .top: XCTAssertEqual(calendar.frame.maxY, shelf.minY - 8, accuracy: 1)
            case .left: XCTAssertEqual(calendar.frame.minX, shelf.maxX + 8, accuracy: 1)
            case .right: XCTAssertEqual(calendar.frame.maxX, shelf.minX - 8, accuracy: 1)
            }
            try click(b)
            try await until { detail() != nil && detail() !== calendar && tools.keepsShelfOpen(on: id) }
            XCTAssertFalse(calendar.isVisible)
            let storage = try XCTUnwrap(detail())
            XCTAssertEqual(edge.isHorizontal ? storage.frame.midX : storage.frame.midY,
                           edge.isHorizontal ? b.x : b.y, accuracy: 3, "Storage anchor on \(edge)")
            XCTAssertFalse(shelf.intersects(storage.frame))
            storage.cancelOperation(nil)
            try await until { detail() == nil && !tools.keepsShelfOpen(on: id) }
            try click(a)
            try await until { detail()?.isVisible == true && tools.keepsShelfOpen(on: id) }
            strip.setShelfPage(.apps, animated: false)
            try await until { detail() == nil && !tools.keepsShelfOpen(on: id) }
        }
    }

}
