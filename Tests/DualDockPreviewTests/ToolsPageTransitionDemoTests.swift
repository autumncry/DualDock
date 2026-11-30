import XCTest
import DualDockCore
@testable import DualDock

final class ToolsPageTransitionDemoTests: XCTestCase {
    func testEachStyleMakesOneRoundTripAndEndsAtTheOriginalToolsPage() {
        for style in DockPageTransition.allCases {
            let demo = ToolsPageTransitionDemo(style: style, start: 0)
            let leg = style.duration(remaining: 1)
            if style != .instant {
                XCTAssertEqual(demo.position(at: 0), 0)
                XCTAssertEqual(demo.position(at: leg / 2), 0.875, accuracy: 0.0001)
                XCTAssertEqual(demo.position(at: demo.duration - leg / 2), 0.125, accuracy: 0.0001)
            }
            XCTAssertEqual(demo.position(at: demo.duration / 2), 1)
            XCTAssertEqual(demo.position(at: demo.duration), 0)
            XCTAssertEqual(demo.position(at: demo.duration + 10), 0)
        }
    }

    func testReduceMotionShowsTheAlternatePageBrieflyWithoutMovingOrFading() {
        for style in DockPageTransition.allCases {
            let demo = ToolsPageTransitionDemo(style: style.effective(reduceMotion: true), start: 0)
            XCTAssertEqual(demo.style, .instant)
            XCTAssertEqual(demo.position(at: 0), 1)
            XCTAssertEqual(demo.position(at: demo.duration / 2), 1)
            XCTAssertEqual(demo.position(at: demo.duration), 0)
        }
    }
}
