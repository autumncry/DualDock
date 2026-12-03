import XCTest
@testable import DualDockCore

final class DockVisibilityPolicyTests: XCTestCase {
    func testDesktopAutoHideCombinationsAndFullscreenIndependence() {
        for always in [false, true] {
            for conditional in [false, true] {
                for maximized in [false, true] {
                    var policy = DockVisibilityPolicy()
                    let desktop = policy.update(now: 0, fullscreen: false, autoHide: conditional,
                        maximized: maximized, autoHideDock: always, pointerAtEdge: false,
                        pointerInsideDock: false, interacting: false)
                    XCTAssertEqual(desktop, !(always || (conditional && maximized)))
                    XCTAssertFalse(policy.update(now: 0.1, fullscreen: true, autoHide: conditional,
                        maximized: maximized, autoHideDock: always, pointerAtEdge: false,
                        pointerInsideDock: true, interacting: true))
                    XCTAssertEqual(policy.update(now: 0.2, fullscreen: false, autoHide: conditional,
                        maximized: maximized, autoHideDock: always, pointerAtEdge: false,
                        pointerInsideDock: false, interacting: false), desktop)
                }
            }
        }
    }

    func testAlwaysHiddenDesktopEdgeDwellLeaveGraceAndInteraction() {
        var state = DockVisibilityPolicy(initiallyVisible: false)
        func update(_ time: Double, edge: Bool = false, inside: Bool = false, interaction: Bool = false) -> Bool {
            state.update(now: time, fullscreen: false, autoHide: false, maximized: false, autoHideDock: true,
                         pointerAtEdge: edge, pointerInsideDock: inside, interacting: interaction)
        }
        XCTAssertFalse(update(0, inside: true, interaction: true))
        XCTAssertFalse(update(0.1, edge: true))
        XCTAssertFalse(update(0.15), "A pass across the edge must reset its dwell")
        XCTAssertFalse(update(0.2, edge: true))
        XCTAssertTrue(update(0.33, edge: true))
        XCTAssertTrue(update(0.45))
        XCTAssertTrue(update(0.5, inside: true))
        XCTAssertTrue(update(0.8, interaction: true))
        XCTAssertTrue(update(1.0))
        XCTAssertFalse(update(1.11))
        XCTAssertFalse(update(1.2, inside: true))
        XCTAssertFalse(update(1.3, edge: true))
        XCTAssertTrue(update(1.43, edge: true))
    }

    func testAlwaysHideDwellsAtEdgeHonorsInteractionAndRehidesOnOrdinaryDesktop() {
        var state = DockVisibilityPolicy()
        func visible(_ time: Double, edge: Bool = false, inside: Bool = false, interacting: Bool = false) -> Bool {
            state.update(now: time, fullscreen: false, autoHide: false, maximized: false, autoHideDock: true,
                         pointerAtEdge: edge, pointerInsideDock: inside, interacting: interacting)
        }
        XCTAssertFalse(visible(0))
        XCTAssertFalse(visible(1, inside: true), "Hidden artwork must not take over underlying windows")
        XCTAssertFalse(visible(2, edge: true))
        XCTAssertFalse(visible(2.09, edge: true))
        XCTAssertFalse(visible(2.1), "Passing the edge should cancel a partial dwell")
        XCTAssertFalse(visible(3, edge: true))
        XCTAssertTrue(visible(3.13, edge: true))
        XCTAssertTrue(visible(4, inside: true))
        XCTAssertTrue(visible(5, interacting: true))
        XCTAssertTrue(visible(5.2), "Grace period lets the pointer reach an owned popup")
        XCTAssertFalse(visible(5.31))
    }

    func testGeneralAndMaximizedOptionsCannotOverrideFullscreen() {
        var state = DockVisibilityPolicy()
        func visible(_ time: Double, _ fullscreen: Bool, _ general: Bool, _ onMaximize: Bool,
                     maximized: Bool = false, edge: Bool = false, inside: Bool = false) -> Bool {
            state.update(now: time, fullscreen: fullscreen, autoHide: onMaximize, maximized: maximized,
                         autoHideDock: general, pointerAtEdge: edge, pointerInsideDock: inside, interacting: false)
        }
        XCTAssertFalse(visible(0, false, true, false))
        XCTAssertTrue(visible(1, false, false, false))
        XCTAssertFalse(visible(2, false, false, true, maximized: true))
        XCTAssertFalse(visible(3, true, false, false))
        XCTAssertFalse(visible(4, true, true, false, edge: true))
        XCTAssertTrue(visible(4.13, true, false, true, edge: true))
        XCTAssertTrue(visible(5, true, true, false, inside: true))
        XCTAssertFalse(visible(6, false, true, false))
        XCTAssertTrue(visible(7, false, false, false))
    }

    func testApproachStripCoversDockInsetOnlyAlongItsSpanAndInsideItsOwnDisplay() {
        let screen = CGRect(x: -900, y: 10, width: 900, height: 760)
        for (edge, body, probe, outside, outsideSpan) in [
            (DockEdge.top, CGRect(x: -700, y: 706, width: 500, height: 56),
             CGPoint(x: -500, y: 763), CGPoint(x: -500, y: 771), CGPoint(x: -800, y: 763)),
            (.bottom, CGRect(x: -700, y: 18, width: 500, height: 56),
             CGPoint(x: -500, y: 15), CGPoint(x: -500, y: 9), CGPoint(x: -800, y: 15)),
            (.left, CGRect(x: -892, y: 210, width: 56, height: 500),
             CGPoint(x: -895, y: 400), CGPoint(x: -901, y: 400), CGPoint(x: -895, y: 100)),
            (.right, CGRect(x: -64, y: 210, width: 56, height: 500),
             CGPoint(x: -5, y: 400), CGPoint(x: 0.1, y: 400), CGPoint(x: -5, y: 100))
        ] {
            let strip = DockVisibilityPolicy.activationRegion(backdrop: body, edge: edge, visibleScreen: screen,
                                                              includingDockInset: true)
            XCTAssertTrue(strip.contains(probe), "Gap unreachable on \(edge)")
            XCTAssertFalse(strip.contains(outside), "Adjacent display or menu bar triggered \(edge)")
            XCTAssertFalse(strip.contains(outsideSpan), "Outside the Dock length on \(edge)")
            XCTAssertFalse(strip.contains(CGPoint(x: body.midX, y: body.midY)), "Whole hidden body triggered \(edge)")
        }
    }

    func testOrdinaryWindowsCoveringDockRemainVisible() {
        let workspace = CGRect(x: 0, y: 0, width: 1800, height: 1129)
        let ordinary = [
            CGRect(x: 637, y: 52, width: 740, height: 796),
            CGRect(x: 0, y: 0, width: 1800, height: 500),
            CGRect(x: 0, y: -10, width: 1800, height: 1129)
        ]
        for frame in ordinary {
            var policy = DockVisibilityPolicy()
            let maximized = DockVisibilityPolicy.isMaximizedWindow(frame, in: workspace)
            XCTAssertTrue(policy.update(now: 0, fullscreen: false, autoHide: true,
                maximized: maximized, pointerAtEdge: false, pointerInsideDock: false, interacting: false),
                "An ordinary window covering Dock must not hide it: \(frame)")
        }
    }

    func testLegacyConfigurationKeepsAutoHideOffAndNewChoicePersists() throws {
        var saved = DockConfiguration()
        saved.dockWidth = 1325.5
        saved.entries = [.init(name: "Group", apps: [.init(id: "test", name: "Test", path: "/Applications/Test.app")], isGroup: true)]
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        legacy["version"] = 7
        legacy.removeValue(forKey: "autoHideWhenObstructed")
        var restored = try JSONDecoder().decode(DockConfiguration.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(restored, saved)
        XCTAssertFalse(restored.autoHideWhenObstructed)
        restored.autoHideWhenObstructed = true
        XCTAssertEqual(try JSONDecoder().decode(DockConfiguration.self, from: JSONEncoder().encode(restored)), restored)
    }

    func testMaximizedAliasPreservesLegacyStorageKeyAndExistingChoice() throws {
        var restored = try JSONDecoder().decode(DockConfiguration.self,
            from: Data("{\"version\":8,\"autoHideWhenObstructed\":true}".utf8))
        XCTAssertTrue(restored.autoHideWhenMaximized)
        restored.autoHideWhenMaximized = false
        XCTAssertFalse(restored.autoHideWhenObstructed)
        restored.autoHideWhenMaximized = true
        let encoded = try JSONEncoder().encode(restored)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["autoHideWhenObstructed"] as? Bool, true)
        XCTAssertNil(object["autoHideWhenMaximized"], "The computed name must not split persisted state")
        XCTAssertEqual(try JSONDecoder().decode(DockConfiguration.self, from: encoded), restored)
    }

    func testWorkspaceFillAllowsRoundingAndSmallSymmetricTilingMargins() {
        let workspace = CGRect(x: 0, y: 0, width: 1800, height: 1129)
        for frame in [workspace,
                      CGRect(x: 0, y: -1, width: 1800, height: 1130),
                      CGRect(x: 0, y: 0, width: 1800, height: 1130),
                      CGRect(x: 2, y: -2, width: 1800, height: 1129),
                      workspace.insetBy(dx: 8, dy: 8),
                      workspace.insetBy(dx: 16, dy: 16),
                      workspace.insetBy(dx: 16, dy: 0)] {
            XCTAssertTrue(DockVisibilityPolicy.isMaximizedWindow(frame, in: workspace), "Expected workspace fill: \(frame)")
        }
    }

    func testCoverageAloneDoesNotMakeAnOrdinaryWindowMaximized() {
        let workspace = CGRect(x: 0, y: 0, width: 1800, height: 1129)
        for frame in [CGRect(x: 0, y: 0, width: 900, height: 1129),
                      CGRect(x: 16, y: 0, width: 1784, height: 1129),
                      CGRect(x: 0, y: 10, width: 1800, height: 1119),
                      CGRect(x: -500, y: -500, width: 3000, height: 2000),
                      workspace.insetBy(dx: 17, dy: 17), .null, .infinite] {
            XCTAssertFalse(DockVisibilityPolicy.isMaximizedWindow(frame, in: workspace), "Ordinary bounds: \(frame)")
        }
        for delta in [CGFloat(10), 32, 100] {
            for frame in [workspace.offsetBy(dx: 0, dy: -delta), workspace.offsetBy(dx: 0, dy: delta),
                          workspace.offsetBy(dx: -delta, dy: 0), workspace.offsetBy(dx: delta, dy: 0)] {
                XCTAssertFalse(DockVisibilityPolicy.isMaximizedWindow(frame, in: workspace), "Shifted full size: \(frame)")
            }
        }
    }

    func testMaximizationIsRelativeToEachDisplayAvailableArea() {
        let main = CGRect(x: 0, y: 0, width: 1800, height: 1129)
        let external = CGRect(x: -2560, y: 809, width: 2560, height: 1409)
        XCTAssertTrue(DockVisibilityPolicy.isMaximizedWindow(external, in: external))
        XCTAssertTrue(DockVisibilityPolicy.isMaximizedWindow(external.insetBy(dx: 12, dy: 12), in: external))
        XCTAssertFalse(DockVisibilityPolicy.isMaximizedWindow(external, in: main))
        XCTAssertFalse(DockVisibilityPolicy.isMaximizedWindow(main, in: external))
        XCTAssertFalse(DockVisibilityPolicy.isMaximizedWindow(main, in: .null))
        XCTAssertFalse(DockVisibilityPolicy.isMaximizedWindow(main, in: .infinite))
        let normalTiledWindows = [CGRect(x: 0, y: 0, width: 900, height: 1129),
                                  CGRect(x: 900, y: 0, width: 900, height: 1129)]
        XCTAssertFalse(normalTiledWindows.contains { DockVisibilityPolicy.isMaximizedWindow($0, in: main) })
    }

    func testTwoAndThreeWindowPartitionsOnEachDisplay() {
        let workspace = CGRect(x: 0, y: 0, width: 1800, height: 1100)
        for origin in [CGPoint.zero, CGPoint(x: -3008, y: 832), CGPoint(x: 340, y: -1691)] {
            func fills(_ tiles: [CGRect]) -> Bool {
                let translated = tiles.map { $0.offsetBy(dx: origin.x, dy: origin.y) }
                return DockVisibilityPolicy.fillsWorkspace(translated, in: workspace.offsetBy(dx: origin.x, dy: origin.y))
            }
            let left = CGRect(x: 0, y: 0, width: 748, height: 1100)
            let right = CGRect(x: 748, y: 0, width: 1052, height: 1100)
            let lower = CGRect(x: 748, y: 0, width: 1052, height: 390)
            let upper = CGRect(x: 748, y: 390, width: 1052, height: 710)
            let insetPanel = CGRect(x: 210, y: 150, width: 720, height: 600)
            XCTAssertTrue(fills([left, right]))
            XCTAssertTrue(fills([lower, insetPanel, left, upper]))
            XCTAssertFalse(fills([left, insetPanel, upper]))
            XCTAssertTrue(fills([CGRect(x: 0, y: 0, width: 1800, height: 600),
                                 CGRect(x: 0, y: 600, width: 1800, height: 500)]))
            let columns = (0..<3).map { CGRect(x: $0 * 600, y: 0, width: 600, height: 1100) }
            let rows = [0, 310, 800, 1100]
            XCTAssertTrue(fills(columns.reversed()))
            XCTAssertTrue(fills((0..<3).map { CGRect(x: 0, y: rows[$0], width: 1800, height: rows[$0 + 1] - rows[$0]) }))
            XCTAssertFalse(fills([columns[0], columns[2], columns[0]]))
        }
    }

    func testTiledWorkspaceAllowsNativeGuttersAndRounding() {
        let workspace = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let rects = [CGRect(x: 16, y: 16, width: 569, height: 368),
                     CGRect(x: 16, y: 416, width: 569, height: 368),
                     CGRect(x: 615, y: 16, width: 569, height: 368),
                     CGRect(x: 615, y: 416, width: 569, height: 368)]
        XCTAssertTrue(DockVisibilityPolicy.fillsWorkspace(rects, in: workspace))
        XCTAssertFalse(DockVisibilityPolicy.fillsWorkspace(Array(rects.dropLast()), in: workspace))
        let left = CGRect(x: -1, y: 1, width: 602, height: 800)
        let right = CGRect(x: 599.5, y: 0, width: 601, height: 800)
        XCTAssertTrue(DockVisibilityPolicy.fillsWorkspace([left, right], in: workspace))
    }

    func testLargeGapsOverlapsAndWindowsFromOtherDisplaysDoNotCompleteATile() {
        let workspace = CGRect(x: 0, y: 0, width: 1800, height: 1129)
        let left = CGRect(x: 0, y: 0, width: 858, height: 1129)
        let right = CGRect(x: 898, y: 0, width: 902, height: 1129)
        XCTAssertFalse(DockVisibilityPolicy.fillsWorkspace([left, right], in: workspace))
        XCTAssertFalse(DockVisibilityPolicy.fillsWorkspace([CGRect(x: 0, y: 0, width: 1000, height: 1129), right], in: workspace))
        XCTAssertFalse(DockVisibilityPolicy.fillsWorkspace([left, right.offsetBy(dx: 0, dy: 90)], in: workspace))
        XCTAssertFalse(DockVisibilityPolicy.fillsWorkspace([left, right.offsetBy(dx: -1800, dy: 0)], in: workspace))
        XCTAssertFalse(DockVisibilityPolicy.fillsWorkspace([left, .null, .infinite], in: workspace))
        XCTAssertFalse(DockVisibilityPolicy.fillsWorkspace([.zero, right], in: .infinite))
        XCTAssertTrue(DockVisibilityPolicy.fillsWorkspace([left, right, workspace], in: workspace))
    }

    func testRestoringOrMovingAWindowOutOfMaximizationShowsDockImmediately() {
        let workspace = CGRect(x: 0, y: 0, width: 1800, height: 1129)
        var state = DockVisibilityPolicy()
        XCTAssertFalse(state.update(now: 0, fullscreen: false, autoHide: true, maximized: true,
                                    pointerAtEdge: false, pointerInsideDock: false, interacting: false))
        let stillCoversDock = workspace.offsetBy(dx: 0, dy: -10)
        XCTAssertTrue(state.update(now: 0.01, fullscreen: false, autoHide: true,
            maximized: DockVisibilityPolicy.isMaximizedWindow(stillCoversDock, in: workspace),
            pointerAtEdge: false, pointerInsideDock: false, interacting: false))
    }

    func testMaximizedWindowHidesUntilEdgeDwellAndPreservesPopupInteraction() {
        var state = DockVisibilityPolicy()
        func update(_ time: Double, edge: Bool = false, inside: Bool = false, interacting: Bool = false) -> Bool {
            state.update(now: time, fullscreen: false, autoHide: true, maximized: true,
                         pointerAtEdge: edge, pointerInsideDock: inside, interacting: interacting)
        }
        XCTAssertFalse(update(0))
        XCTAssertFalse(update(0.1, inside: true), "Covered body is not an invisible activation target")
        XCTAssertFalse(update(1, edge: true))
        XCTAssertFalse(update(1.1, edge: true))
        XCTAssertTrue(update(1.13, edge: true))
        XCTAssertTrue(update(1.2), "Allow crossing the gap from screen edge to Dock")
        XCTAssertTrue(update(1.25, inside: true))
        XCTAssertTrue(update(3, interacting: true), "Folder/menu/preview owns the reveal")
        XCTAssertTrue(update(3.2))
        XCTAssertFalse(update(3.31))
    }

    func testFullscreenHidesImmediatelyAndNormalDesktopRestoresImmediately() {
        var state = DockVisibilityPolicy()
        XCTAssertFalse(state.update(now: 0, fullscreen: true, autoHide: true, maximized: false,
                                    pointerAtEdge: true, pointerInsideDock: true, interacting: true))
        XCTAssertTrue(state.update(now: 0.01, fullscreen: false, autoHide: true, maximized: false,
                                   pointerAtEdge: false, pointerInsideDock: false, interacting: false))
        XCTAssertFalse(state.update(now: 0.02, fullscreen: true, autoHide: false, maximized: false,
                                    pointerAtEdge: false, pointerInsideDock: false, interacting: false))
    }

    func testDisablingAutoHideAndIndependentDisplays() {
        var first = DockVisibilityPolicy(), second = DockVisibilityPolicy()
        XCTAssertFalse(first.update(now: 0, fullscreen: true, autoHide: true, maximized: false,
                                    pointerAtEdge: false, pointerInsideDock: false, interacting: false))
        XCTAssertTrue(second.update(now: 0, fullscreen: false, autoHide: false, maximized: true,
                                    pointerAtEdge: false, pointerInsideDock: false, interacting: false))
        XCTAssertTrue(first.update(now: 0.1, fullscreen: false, autoHide: false, maximized: true,
                                   pointerAtEdge: false, pointerInsideDock: false, interacting: false))
    }

    func testFullscreenRevealsAfterDwellWithoutMaximizeOptionAndHidesAfterLeaving() {
        var state = DockVisibilityPolicy()
        func update(_ time: Double, edge: Bool = false, inside: Bool = false, interacting: Bool = false) -> Bool {
            state.update(now: time, fullscreen: true, autoHide: false, maximized: false,
                         pointerAtEdge: edge, pointerInsideDock: inside, interacting: interacting)
        }
        XCTAssertFalse(update(0, inside: true, interacting: true), "Old desktop interaction cannot reveal fullscreen")
        XCTAssertFalse(update(1, edge: true))
        XCTAssertFalse(update(1.1, edge: true))
        XCTAssertTrue(update(1.13, edge: true))
        XCTAssertTrue(update(1.2), "Keep the crossing gap open")
        XCTAssertTrue(update(1.25, inside: true))
        XCTAssertTrue(update(4, interacting: true), "An open group/preview owns the reveal")
        XCTAssertTrue(update(4.2))
        XCTAssertFalse(update(4.31))
        XCTAssertFalse(update(5, inside: true), "A hidden body is not an activation target")
        XCTAssertFalse(update(5.1, edge: true))
        XCTAssertTrue(update(5.23, edge: true), "Repeated edge reveal must work")
    }

    func testEnteringFullscreenResetsExistingMaximizedRevealAndOnlyAffectsThatDisplay() {
        var first = DockVisibilityPolicy(), second = DockVisibilityPolicy()
        XCTAssertTrue(first.update(now: 0, fullscreen: false, autoHide: true, maximized: true,
                                   pointerAtEdge: false, pointerInsideDock: true, interacting: false))
        XCTAssertFalse(first.update(now: 0.1, fullscreen: true, autoHide: true, maximized: false,
                                    pointerAtEdge: true, pointerInsideDock: true, interacting: true))
        XCTAssertTrue(second.update(now: 0.1, fullscreen: false, autoHide: true, maximized: false,
                                    pointerAtEdge: false, pointerInsideDock: false, interacting: false))
        XCTAssertTrue(first.update(now: 0.23, fullscreen: true, autoHide: true, maximized: false,
                                   pointerAtEdge: true, pointerInsideDock: false, interacting: false))
        XCTAssertTrue(first.update(now: 0.24, fullscreen: false, autoHide: true, maximized: false,
                                   pointerAtEdge: false, pointerInsideDock: false, interacting: false))
        XCTAssertFalse(first.update(now: 0.3, fullscreen: true, autoHide: false, maximized: false,
                                    pointerAtEdge: false, pointerInsideDock: true, interacting: true),
                       "Re-entering fullscreen requires a new edge gesture")
    }

    func testPointerAlreadyUsingVisibleDockDoesNotLoseItWhenWindowArrives() {
        var state = DockVisibilityPolicy()
        XCTAssertTrue(state.update(now: 0, fullscreen: false, autoHide: true, maximized: true,
                                   pointerAtEdge: false, pointerInsideDock: true, interacting: false))
        XCTAssertTrue(state.update(now: 0.2, fullscreen: false, autoHide: true, maximized: true,
                                   pointerAtEdge: false, pointerInsideDock: false, interacting: false))
        XCTAssertFalse(state.update(now: 0.31, fullscreen: false, autoHide: true, maximized: true,
                                    pointerAtEdge: false, pointerInsideDock: false, interacting: false))
    }

    func testObstructionUsesVisibleBodyAndIgnoresTouchingEdges() {
        let body = CGRect(x: 200, y: 8, width: 600, height: 64)
        XCTAssertTrue(DockVisibilityPolicy.isObstructed(body, by: [CGRect(x: 0, y: 0, width: 1000, height: 700)]))
        XCTAssertFalse(DockVisibilityPolicy.isObstructed(body, by: [CGRect(x: 0, y: 72, width: 1000, height: 700)]))
        XCTAssertFalse(DockVisibilityPolicy.isObstructed(body, by: [CGRect(x: 0, y: 120, width: 1000, height: 700)]))
        XCTAssertFalse(DockVisibilityPolicy.isObstructed(body, by: [.null, .infinite]))
    }

    func testFourActivationEdgesUseAvailableAreaAndDockSpan() {
        let screen = CGRect(x: -1600, y: 200, width: 1600, height: 900)
        let horizontal = CGRect(x: -1300, y: 208, width: 1000, height: 64)
        let vertical = CGRect(x: -1592, y: 350, width: 64, height: 600)
        XCTAssertEqual(DockVisibilityPolicy.activationRegion(backdrop: horizontal, edge: .bottom, visibleScreen: screen),
                       CGRect(x: -1300, y: 200, width: 1000, height: 3))
        XCTAssertEqual(DockVisibilityPolicy.activationRegion(backdrop: horizontal, edge: .top, visibleScreen: screen),
                       CGRect(x: -1300, y: 1097, width: 1000, height: 3))
        XCTAssertEqual(DockVisibilityPolicy.activationRegion(backdrop: vertical, edge: .left, visibleScreen: screen),
                       CGRect(x: -1600, y: 350, width: 3, height: 600))
        XCTAssertEqual(DockVisibilityPolicy.activationRegion(backdrop: vertical, edge: .right, visibleScreen: screen),
                       CGRect(x: -3, y: 350, width: 3, height: 600))
    }
}
