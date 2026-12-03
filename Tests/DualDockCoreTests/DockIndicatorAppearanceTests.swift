import XCTest
@testable import DualDockCore

final class DockIndicatorAppearanceTests: XCTestCase {
    func testConfigurationRoundTripClampsAndRestoresLegacyStyle() throws {
        let decoder = JSONDecoder()
        let original = try decoder.decode(DockConfiguration.self, from: Data(#"{"badgeScale":1.8}"#.utf8))
        XCTAssertEqual(original.runningIndicator, DockIndicatorAppearance())
        let data = Data(#"{"shape":"square","color":{"red":0.15,"green":0.8,"blue":0.3},"normalSize":0,"hoverSize":50,"distance":3.5}"#.utf8)
        let style = try decoder.decode(DockIndicatorAppearance.self, from: data)
        XCTAssertEqual(style.shape, .square)
        XCTAssertEqual(style.normalSize, 2)
        XCTAssertEqual(style.hoverSize, 10)
        XCTAssertEqual(style.distance, 3.5)
        var saved = original
        saved.runningIndicator = style
        XCTAssertEqual(try decoder.decode(DockConfiguration.self, from: JSONEncoder().encode(saved)), saved)
        saved.runningIndicator = .init()
        XCTAssertEqual(saved, original)
    }

    func testIndicatorsUseVisibleArtworkWithoutChangingGeometryOnAnyEdge() {
        var custom = DockIndicatorAppearance()
        custom.shape = .capsule
        custom.normalSize = 3
        custom.hoverSize = 8
        custom.distance = 4
        let ink = CGRect(x: 0.18, y: 0.15, width: 0.65, height: 0.62)
        for edge in DockEdge.allCases {
            for ratio: CGFloat? in [nil, 20] {
                let layout = DockGeometry.make(count: 2, edge: edge,
                    style: .init(iconSize: 32, barThickness: 84, gap: 8, leadingPadding: 8, trailingPadding: 8,
                                 magnificationScale: 1.6, contentBounds: [ink, ink], spacingPercent: ratio),
                    maximumLength: 600, focusIndex: 0)
                for i in 0..<2 {
                    let standard = layout.indicatorFrame(at: i, appearance: .init(), hovered: true, backingScale: 2)
                    XCTAssertEqual(standard, layout.dotFrames[i])
                    let active = i == 0
                    let indicator = layout.indicatorFrame(at: i, appearance: custom, hovered: active, backingScale: 2)
                    let canonical = layout.documentTransform.rectToCanonical(indicator)
                    let artwork = layout.canonicalIndicatorContent(at: i)
                    XCTAssertEqual(canonical.midX, artwork.midX, accuracy: 0.25)
                    XCTAssertEqual(artwork.minY - canonical.maxY, 4, accuracy: 0.5)
                    XCTAssertEqual(canonical.height, active ? 8 : 3)
                    XCTAssertEqual(canonical.width, 2 * canonical.height)
                    XCTAssertTrue(layout.tileFrames[i].contains(indicator))
                }
            }
        }
    }
}
