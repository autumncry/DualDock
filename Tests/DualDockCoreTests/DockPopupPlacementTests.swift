import XCTest
@testable import DualDockCore

final class DockPopupPlacementTests: XCTestCase {
    func testExpandedGroupFollowsTheInwardPaintedEdgeOfFolderOrDock() throws {
        let screen = CGRect(x: -1440, y: -720, width: 1440, height: 900)
        for edge in DockEdge.allCases {
            let transform = DockAxisTransform(edge: edge, length: edge.isHorizontal ? screen.width : screen.height,
                                      thickness: edge.isHorizontal ? screen.height : screen.width)
            func onScreen(_ box: CGRect) -> CGRect {
                transform.rectToPhysical(box).offsetBy(dx: screen.minX, dy: screen.minY)
            }
            let dock = onScreen(CGRect(x: 90, y: 8, width: 610, height: 75))
            for side in [42.0, 87.5] {
                let folder = onScreen(CGRect(x: 260, y: 16, width: side, height: side))
                let popup = try XCTUnwrap(DockPopupPlacement.groupFrame(size: .init(width: 290, height: 64),
                    folder: folder, dock: dock, edge: edge, visibleScreen: screen))
                let envelope = folder.union(dock)
                let gap: CGFloat = switch edge {
                case .bottom: popup.minY - envelope.maxY
                case .top: envelope.minY - popup.maxY
                case .left: popup.minX - envelope.maxX
                case .right: envelope.minX - popup.maxX
                }
                XCTAssertTrue((5..<6).contains(gap), "\(edge): \(gap)")
                XCTAssertEqual(edge.isHorizontal ? popup.midX : popup.midY, edge.isHorizontal ? folder.midX : folder.midY)
                XCTAssertTrue(screen.contains(popup))
            }
        }
    }

    func testWideGroupStaysBesideASideDockAndLimitsTheScrollableViewport() throws {
        let screen = CGRect(x: 0, y: 0, width: 800, height: 500)
        let dock = CGRect(x: 8, y: 15, width: 120, height: 470)
        let folder = CGRect(x: 38, y: 45, width: 115, height: 115)
        let frame = try XCTUnwrap(DockPopupPlacement.groupFrame(size: CGSize(width: 1400, height: 60),
            folder: folder, dock: dock, edge: .left, visibleScreen: screen))
        XCTAssertEqual(frame.minX, folder.maxX + 5)
        XCTAssertEqual(frame.maxX, 792)
    }

    func testPopupsOpenInwardOnEveryEdge() {
        let screen = CGRect(x: -1800, y: 200, width: 1800, height: 1100)
        let anchors: [DockEdge: CGRect] = [
            .bottom: .init(x: -900, y: 220, width: 48, height: 48),
            .top: .init(x: -900, y: 1200, width: 48, height: 48),
            .left: .init(x: -1780, y: 700, width: 48, height: 48),
            .right: .init(x: -68, y: 700, width: 48, height: 48)
        ]
        for edge in DockEdge.allCases {
            let source = anchors[edge]!
            let popup = DockPopupPlacement.frame(size: CGSize(width: 300, height: 180), anchor: source,
                                                 edge: edge, visibleScreen: screen)
            XCTAssertTrue(screen.contains(popup))
            switch edge {
            case .bottom: XCTAssertEqual(popup.minY, source.maxY + 10)
            case .top: XCTAssertEqual(popup.maxY, source.minY - 10)
            case .left: XCTAssertEqual(popup.minX, source.maxX + 10)
            case .right: XCTAssertEqual(popup.maxX, source.minX - 10)
            }
            let bridge = DockPopupPlacement.bridge(source: source, popup: popup, edge: edge)
            XCTAssertNotNil(bridge)
            XCTAssertFalse(bridge!.contains(CGPoint(x: source.midX, y: source.midY)))
        }
    }

    func testClampedOverlappingPopupDoesNotCreateInvalidBridge() {
        let source = CGRect(x: 100, y: 100, width: 50, height: 50)
        for edge in DockEdge.allCases {
            XCTAssertNil(DockPopupPlacement.bridge(source: source, popup: source.insetBy(dx: -10, dy: -10), edge: edge))
        }
        let frame = DockPopupPlacement.frame(size: CGSize(width: 2000, height: 2000), anchor: source,
                                             edge: .top, visibleScreen: CGRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 800, height: 600).contains(frame))
    }

    func testMenuOriginFacesInwardAndStaysOnScreen() {
        let screen = CGRect(x: -1800, y: 200, width: 1800, height: 1100)
        let icon = CGRect(x: -1000, y: 700, width: 48, height: 48)
        let size = CGSize(width: 220, height: 240)
        for edge in DockEdge.allCases {
            let origin = DockMenuPlacement.origin(icon: icon, menuSize: size, visibleScreen: screen, edge: edge)
            let menu = CGRect(x: origin.x, y: origin.y - size.height, width: size.width, height: size.height)
            XCTAssertTrue(screen.contains(menu))
            switch edge {
            case .bottom: XCTAssertGreaterThan(menu.minY, icon.maxY)
            case .top: XCTAssertLessThan(menu.maxY, icon.minY)
            case .left: XCTAssertGreaterThan(menu.minX, icon.maxX)
            case .right: XCTAssertLessThan(menu.maxX, icon.minX)
            }
        }
    }
}
