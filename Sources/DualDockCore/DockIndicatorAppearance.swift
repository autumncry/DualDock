import Foundation

public enum DockIndicatorShape: String, Codable, CaseIterable, Sendable {
    case circle, capsule, square
}

/// Running status artwork, in logical screen points. A nil color follows the
/// current system appearance; restoring the default also restores optical dot sizing.
public struct DockIndicatorAppearance: Codable, Equatable, Sendable {
    public static let sizeRange: ClosedRange<Double> = 2...10
    public static let distanceRange: ClosedRange<Double> = 0...10
    public var shape: DockIndicatorShape = .circle
    public var color: DockRGBColor?
    public var normalSize: Double = 4
    public var hoverSize: Double = 4
    public var distance: Double = 3

    public init() {}

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        shape = (try? fields.decode(DockIndicatorShape.self, forKey: .shape)) ?? .circle
        color = try? fields.decode(DockRGBColor.self, forKey: .color)
        normalSize = (try? fields.decode(Double.self, forKey: .normalSize)) ?? 4
        hoverSize = (try? fields.decode(Double.self, forKey: .hoverSize)) ?? 4
        distance = (try? fields.decode(Double.self, forKey: .distance)) ?? 3
        normalize()
    }

    mutating func normalize() {
        normalSize = Self.clamp(normalSize, to: Self.sizeRange, fallback: 4)
        hoverSize = Self.clamp(hoverSize, to: Self.sizeRange, fallback: 4)
        distance = Self.clamp(distance, to: Self.distanceRange, fallback: 3)
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }

    public func cornerRadius(in rect: CGRect) -> CGFloat {
        let side = min(rect.width, rect.height)
        return shape == .square ? side * 0.2 : side / 2
    }

    public func usesSystemGeometry(hovered: Bool) -> Bool {
        shape == .circle && (hovered ? hoverSize : normalSize) == 4 && distance == 3
    }

    /// Calculate on the unrotated row so "distance" always measures from
    /// the visible artwork towards the display edge, including vertical Docks.
    public func canonicalFrame(content: CGRect, tile: CGRect, defaultFrame: CGRect,
                               hovered: Bool, backingScale: CGFloat) -> CGRect {
        let requested = CGFloat(hovered ? hoverSize : normalSize)
        if usesSystemGeometry(hovered: hovered) { return defaultFrame }
        let scale = backingScale.isFinite ? max(1, backingScale) : 1
        let artEdge = floor(content.minY * scale) / scale
        let outerEdge = ceil(max(0, tile.minY) * scale) / scale
        let outward = outerEdge + min(1, max(0, artEdge - outerEdge - 2))
        let available = max(0, artEdge - outward)
        let size = min((requested * scale).rounded() / scale, available)
        guard size > 0, tile.width > 0 else { return .zero }
        let length = min(tile.width, shape == .capsule ? 2 * size : size)
        let gap = min(available - size, (CGFloat(distance) * scale).rounded() / scale)
        let x = min(max(((content.midX - length / 2) * scale).rounded() / scale, tile.minX), tile.maxX - length)
        return CGRect(x: x, y: artEdge - size - gap, width: length, height: size)
    }
}

extension DockGeometry {
    public func indicatorFrame(at index: Int, appearance: DockIndicatorAppearance,
                               hovered: Bool, backingScale: CGFloat) -> CGRect {
        let frame = appearance.canonicalFrame(content: canonicalIndicatorContent(at: index), tile: canonicalTileFrames[index],
            defaultFrame: canonicalDotFrames[index], hovered: hovered, backingScale: backingScale)
        return documentTransform.rectToPhysical(frame)
    }
}
