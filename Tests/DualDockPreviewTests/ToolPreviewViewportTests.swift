import AppKit
import SwiftUI
import XCTest
import DualDockCore
@testable import DualDock

private final class DemoChoice: ObservableObject {
    @Published var style: DockPageTransition = .slide
}

private struct OverflowingPreview: View {
    @ObservedObject var choice: DemoChoice
    let tools: DockToolsStore
    let layout: ShelfLayout

    var body: some View {
        DockToolsLayoutCanvas(store: tools, layout: .constant(layout), isEditing: false,
                              onDropCatalog: { _, _ in }, onEditDestination: { _ in },
                              pageTransition: choice.style)
            .frame(width: 350).padding(12)
    }
}

@MainActor
final class ToolPreviewViewportTests: XCTestCase {
    func testOverflowingPreviewKeepsScrollerStationaryAndRetainsItsOffset() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tools = DockToolsStore(directory: directory)
        defer { tools.stop() }
        let layout = ShelfLayout(slots: [.music, .calendar, .todo, .focusTimer, .systemStatus, .battery]
            .map { .init(span: 3, cards: [.init(kind: $0)]) })
        let choice = DemoChoice()
        let host = NSHostingView(rootView: OverflowingPreview(choice: choice, tools: tools, layout: layout))
        let panel = NSPanel(contentRect: NSRect(x: -8500, y: -8500, width: 374, height: 86),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.close() }
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(scrollView(in:)).first
        }
        try await Task.sleep(for: .milliseconds(80))
        let scroll = try XCTUnwrap(scrollView(in: host))
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = false
        scroll.tile()
        let bar = try XCTUnwrap(scroll.horizontalScroller)
        XCTAssertGreaterThan(scroll.documentView?.bounds.width ?? 0, scroll.contentView.bounds.width)
        scroll.contentView.scroll(to: NSPoint(x: 132, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(80))
        let x = scroll.contentView.bounds.minX
        XCTAssertGreaterThan(x, 100)
        let baseline = bar.convert(bar.bounds, to: host)
        XCTAssertGreaterThan(baseline.height, 0)
        choice.style = .slideAndFade
        // Sample travel, hold, and return, including the moment the sample page fills the viewport.
        for delay in [55, 130, 330, 490, 510] {
            try await Task.sleep(for: .milliseconds(delay))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(bar.convert(bar.bounds, to: host).midY, baseline.midY, accuracy: 0.5)
            XCTAssertEqual(scroll.contentView.bounds.minX, x, accuracy: 0.5)
            XCTAssertFalse(scroll.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(scroll.horizontalScroller === bar)
        }
    }
}
