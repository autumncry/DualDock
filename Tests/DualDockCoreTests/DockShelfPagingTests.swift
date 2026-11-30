import XCTest
@testable import DualDockCore

final class DockShelfPagingTests: XCTestCase {
    func testDirectionalDragAndMomentum() {
        var swipe = DockShelfGesture()
        func feed(_ phase: DockShelfGesture.Phase, _ along: CGFloat = 0, _ across: CGFloat = 0,
                  _ page: DockShelfPage = .apps, enabled: Bool = true) -> DockShelfGesture.Result {
            swipe.update(phase: phase, along: along, across: across, travel: 60, page: page, enabled: enabled)
        }
        XCTAssertEqual(feed(.began), .pass)
        XCTAssertEqual(feed(.changed, 2, 30), .preview(0.5))
        XCTAssertEqual(feed(.ended), .settle(.tools, position: 1))
        XCTAssertEqual(feed(.momentum, 3, 90, .tools), .consume)
        XCTAssertEqual(feed(.momentum, 3, -90, .tools), .consume)
        XCTAssertEqual(feed(.wheel, 0, 100, .tools), .pass)
        XCTAssertEqual(feed(.began, 0, -22, .tools), .preview(1 - 22 / 60.0))
        XCTAssertEqual(feed(.ended, 0, -5, .tools), .settle(.apps, position: 0))
    }

    func testContentAxisAndCancelledPagingDoNotFlip() {
        var swipe = DockShelfGesture()
        func feed(_ phase: DockShelfGesture.Phase, _ along: CGFloat, _ across: CGFloat) -> DockShelfGesture.Result {
            swipe.update(phase: phase, along: along, across: across, travel: 60, page: .apps, enabled: true)
        }
        XCTAssertEqual(feed(.began, 0, 0), .pass)
        XCTAssertEqual(feed(.changed, 20, 1), .pass)
        XCTAssertEqual(feed(.changed, 0, 100), .pass)
        XCTAssertEqual(feed(.ended, 0, 0), .pass)
        XCTAssertEqual(feed(.momentum, 0, 100), .pass)
        XCTAssertEqual(feed(.began, 0, 9), .preview(0.15))
        XCTAssertEqual(feed(.ended, 0, 0), .settle(.apps, position: 0))
        XCTAssertEqual(feed(.began, 0, 120), .preview(1))
        XCTAssertEqual(feed(.cancelled, 0, 0), .settle(.apps, position: 0))
    }

    func testBlockedBeginningCannotAcquireMidGesture() {
        var swipe = DockShelfGesture()
        XCTAssertEqual(swipe.update(phase: .began, along: 0, across: 12, travel: 60, page: .apps, enabled: false), .pass)
        XCTAssertEqual(swipe.update(phase: .changed, along: 0, across: 60, travel: 60, page: .apps, enabled: true), .pass)
        XCTAssertEqual(swipe.update(phase: .ended, along: 0, across: 0, travel: 60, page: .apps, enabled: true), .pass)
    }

    func testSuccessiveSwipesCycleBothDirectionsAndIgnoreMomentum() {
        for direction: CGFloat in [-1, 1] {
            var gesture = DockShelfGesture()
            var page = DockShelfPage.apps
            for _ in 0..<8 {
                let start = page.position
                XCTAssertEqual(gesture.update(phase: .began, along: 0, across: 15 * direction,
                                              travel: 60, page: page, enabled: true), .preview(start + 0.25 * direction))
                XCTAssertEqual(gesture.update(phase: .changed, along: 0, across: 180 * direction,
                                              travel: 60, page: page, enabled: true), .preview(start + direction))
                XCTAssertEqual(gesture.update(phase: .ended, along: 0, across: 0,
                                              travel: 60, page: page, enabled: true),
                               .settle(page.other, position: start + direction))
                page = page.other
                XCTAssertEqual(gesture.update(phase: .momentum, along: 0, across: direction * 240,
                                              travel: 60, page: page, enabled: true), .consume)
                XCTAssertEqual(gesture.update(phase: .ended, along: 0, across: 0,
                                              travel: 60, page: page, enabled: true), .pass)
            }
        }
    }

    func testReversingOrCancellingContactOnEitherSide() {
        for page in [DockShelfPage.apps, .tools] {
            for direction: CGFloat in [-1, 1] {
                var gesture = DockShelfGesture()
                func feed(_ phase: DockShelfGesture.Phase, _ step: CGFloat) -> DockShelfGesture.Result {
                    gesture.update(phase: phase, along: 0, across: step * direction, travel: 100, page: page, enabled: true)
                }
                XCTAssertEqual(feed(.began, 75), .preview(page.position + 0.75 * direction))
                XCTAssertEqual(feed(.changed, -50), .preview(page.position + 0.25 * direction))
                XCTAssertEqual(feed(.ended, 0), .settle(page, position: page.position))
                XCTAssertEqual(feed(.began, 50), .preview(page.position + 0.5 * direction))
                XCTAssertEqual(feed(.changed, -125), .preview(page.position - 0.75 * direction))
                XCTAssertEqual(feed(.ended, 0), .settle(page.other, position: page.position - direction))
                XCTAssertEqual(feed(.began, -50), .preview(page.position - 0.5 * direction))
                XCTAssertEqual(feed(.cancelled, 0), .settle(page, position: page.position))
            }
        }
    }

    func testSameDirectionRegrabDuringSettlementUsesNewContactTravel() {
        for direction: CGFloat in [-1, 1] {
            var gesture = DockShelfGesture()
            let target = direction // Tools was just committed, approached from Apps.
            func feed(_ phase: DockShelfGesture.Phase, _ delta: CGFloat) -> DockShelfGesture.Result {
                gesture.update(phase: phase, along: 0, across: delta * direction, travel: 100, page: .tools,
                               enabled: true, displayedPosition: 0.25 * direction, committedPosition: target)
            }
            XCTAssertEqual(feed(.began, 12.5), .preview(0.375 * direction))
            XCTAssertEqual(feed(.ended, 0), .settle(.tools, position: target))
            XCTAssertEqual(feed(.began, -12.5), .preview(0.125 * direction))
            XCTAssertEqual(feed(.ended, 0), .settle(.tools, position: target))
            XCTAssertEqual(feed(.began, 50), .preview(0.75 * direction))
            XCTAssertEqual(feed(.ended, 0), .settle(.apps, position: 2 * direction))
        }
    }

    func testRegrabFarBehindCommitKeepsVisibleLayersContinuous() {
        var gesture = DockShelfGesture()
        // At 0.5, the nearest copy of the committed Apps page is 0, even
        // though the still-running settlement is targeting Apps at 2.
        XCTAssertEqual(gesture.update(phase: .began, along: 0, across: 25, travel: 100, page: .apps,
                                      enabled: true, displayedPosition: 0.5, committedPosition: 2), .preview(0.75))
        XCTAssertEqual(gesture.update(phase: .ended, along: 0, across: 0, travel: 100, page: .apps,
                                      enabled: true), .settle(.apps, position: 0))
    }

    func testPageMotionPreferenceSurvivesRelaunchAndOldSettingsKeepTheDefault() throws {
        let decoder = JSONDecoder()
        for mode in DockPageTransition.allCases {
            var config = DockConfiguration()
            config.pageTransition = mode
            let restored = try decoder.decode(DockConfiguration.self, from: JSONEncoder().encode(config))
            XCTAssertEqual(restored.pageTransition, mode)
        }
        XCTAssertEqual(try decoder.decode(DockConfiguration.self, from: Data("{}".utf8)).pageTransition, .slide)
        XCTAssertEqual(try decoder.decode(DockConfiguration.self, from: Data(#"{"pageTransition":"future-mode"}"#.utf8)).pageTransition, .slide)
    }

    func testMotionStylesAndReducedMotion() {
        for style in DockPageTransition.allCases {
            XCTAssertEqual(style.effective(reduceMotion: true), .instant)
            XCTAssertEqual(style.effective(reduceMotion: false), style)
        }
        XCTAssertEqual(DockPageTransition.slide.visual(displacement: 0.5).offset, 0.5)
        XCTAssertEqual(DockPageTransition.slide.visual(displacement: 0.5).opacity, 1)
        XCTAssertEqual(DockPageTransition.crossfade.visual(displacement: -0.5).offset, 0)
        XCTAssertEqual(DockPageTransition.crossfade.visual(displacement: -0.5).opacity, 0.5)
        let gentle = DockPageTransition.slideAndFade.visual(displacement: -0.5)
        XCTAssertLessThan(gentle.offset, 0)
        XCTAssertGreaterThan(gentle.offset, -0.5)
        XCTAssertEqual(gentle.opacity, 0.5)
        XCTAssertGreaterThan(DockPageTransition.slide.duration(remaining: 1), 0.35)
        XCTAssertLessThan(DockPageTransition.slide.duration(remaining: 0.25), DockPageTransition.slide.duration(remaining: 1))
        XCTAssertEqual(DockPageTransition.instant.duration(remaining: 1), 0)
        XCTAssertEqual(DockPageTransition.slide.duration(remaining: 0), 0)
    }

    func testReverseMidAnimationStartsAtTheDisplayedFractionAndCommitsOnlyOnce() {
        var gesture = DockShelfGesture()
        XCTAssertEqual(gesture.update(phase: .began, along: 0, across: 0, travel: 120, page: .tools,
                                      enabled: true, displayedPosition: 0.7), .pass)
        XCTAssertEqual(gesture.update(phase: .changed, along: 0, across: -24, travel: 120, page: .tools,
                                      enabled: true, displayedPosition: 0.7), .preview(0.7 - 24.0 / 120))
        XCTAssertEqual(gesture.update(phase: .ended, along: 0, across: 0, travel: 120, page: .tools,
                                      enabled: true), .settle(.apps, position: 0))
        XCTAssertEqual(gesture.update(phase: .momentum, along: 0, across: -80, travel: 120, page: .apps,
                                      enabled: true), .consume)
    }
}
