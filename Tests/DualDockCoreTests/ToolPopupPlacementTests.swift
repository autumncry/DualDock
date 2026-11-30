import XCTest
@testable import DualDockCore

final class ToolPopupPlacementTests: XCTestCase {
    func testAllEdgesUseTheShelfBoundaryAndTheCardCenter() throws {
        let screen = CGRect(x: -1250, y: 210, width: 700, height: 620)
        for edge in DockEdge.allCases {
            let dock: CGRect
            switch edge {
            case .bottom: dock = CGRect(x: -1210, y: 215, width: 590, height: 82)
            case .top: dock = CGRect(x: -1210, y: 706, width: 590, height: 82)
            case .left: dock = CGRect(x: -1245, y: 240, width: 82, height: 545)
            case .right: dock = CGRect(x: -637, y: 240, width: 82, height: 545)
            }
            let card = CGRect(x: dock.midX-18, y: dock.midY-15, width: 36, height: 30)
            for size in [CGSize(width: 290, height: 180), CGSize(width: 290, height: 406),
                         CGSize(width: 1200, height: 1600)] {
                let frame = try XCTUnwrap(DockPopupPlacement.toolFrame(size: size, card: card, dock: dock, edge: edge, visibleScreen: screen))
                XCTAssertTrue(screen.insetBy(dx: 8, dy: 8).contains(frame))
                XCTAssertFalse(dock.intersects(frame))
                switch edge {
                case .bottom: XCTAssertEqual(frame.minY, dock.maxY + 8)
                case .top: XCTAssertEqual(frame.maxY, dock.minY - 8)
                case .left: XCTAssertEqual(frame.minX, dock.maxX + 8)
                case .right: XCTAssertEqual(frame.maxX, dock.minX - 8)
                }
                if size.width < 700 {
                    XCTAssertEqual(edge.isHorizontal ? frame.midX : frame.midY,
                                   edge.isHorizontal ? card.midX : card.midY, accuracy: 1)
                }
            }
        }
    }

    func testCalendarOnShortScreenAndCardNearCorner() throws {
        let screen = CGRect(x: 0, y: 0, width: 500, height: 320)
        let dock = CGRect(x: 0, y: 3, width: 460, height: 67)
        let card = CGRect(x: 3, y: 10, width: 35, height: 48)
        let frame = try XCTUnwrap(DockPopupPlacement.toolFrame(size: .init(width: 290, height: 420),
            card: card, dock: dock, edge: .bottom, visibleScreen: screen))
        XCTAssertEqual(frame, CGRect(x: 8, y: 78, width: 290, height: 234))
        XCTAssertNil(DockPopupPlacement.toolFrame(size: .init(width: 290, height: 420), card: card,
            dock: screen, edge: .bottom, visibleScreen: screen))
    }
}
