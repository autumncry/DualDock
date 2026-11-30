import Foundation
import CoreGraphics

public enum DockShelfPage: String, Codable, Sendable {
    case apps, tools

    public var other: Self { self == .apps ? .tools : .apps }
    public var position: CGFloat { self == .apps ? 0 : 1 }
}

public enum DockPageTransition: String, Codable, CaseIterable, Sendable {
    case slide, slideAndFade, crossfade, instant

    public func effective(reduceMotion: Bool) -> Self { reduceMotion ? .instant : self }

    /// Offset is a fraction of the shelf thickness. Opacity stays at full strength
    /// on a sliding page; fading pages use the same progress for both layers.
    public func visual(displacement: CGFloat) -> (offset: CGFloat, opacity: Float) {
        let alpha = Float(max(0, 1 - abs(displacement)))
        switch self {
        case .slide: return (displacement, 1)
        case .slideAndFade: return (0.32 * displacement, alpha)
        case .crossfade: return (0, alpha)
        case .instant: return (0, 1)
        }
    }

    public func duration(remaining: CGFloat) -> TimeInterval {
        let fullDuration: TimeInterval
        switch self {
        case .slide: fullDuration = 0.46
        case .slideAndFade: fullDuration = 0.40
        case .crossfade: fullDuration = 0.32
        case .instant: return 0
        }
        return fullDuration * sqrt(Double(min(1, max(0, remaining))))
    }

    /// The compositor uses a cubic ease-out with control points (⅓, 1), (⅔, 1).
    public static func settledPosition(from: CGFloat, to: CGFloat, fraction: TimeInterval) -> CGFloat {
        let t = min(1, max(0, fraction))
        return to + (from - to) * CGFloat(pow(1 - t, 3))
    }

    public static func trackingDistance(thickness: CGFloat) -> CGFloat {
        max(96, min(220, 1.8 * thickness))
    }
}

/// One trackpad contact stream has a single owner. Momentum continues to
/// belong to that owner, even though it arrives after the fingers lift.
public struct DockShelfGesture: Sendable {
    public enum Phase { case began, changed, ended, cancelled, momentum, wheel }
    public enum Result: Equatable {
        case pass, consume
        case preview(CGFloat)
        case settle(DockShelfPage)
    }
    private enum Axis { case waiting, along, across }
    private var axis: Axis = .waiting
    private var inContact = false
    private var consumeMomentum = false
    private var along: CGFloat = 0
    private var across: CGFloat = 0
    private var startPage: DockShelfPage = .apps
    private var startPosition: CGFloat = 0

    public init() {}

    public mutating func update(phase: Phase, along deltaAlong: CGFloat, across deltaAcross: CGFloat,
                                travel: CGFloat, page: DockShelfPage, enabled: Bool, displayedPosition: CGFloat? = nil) -> Result {
        if phase == .momentum { return consumeMomentum ? .consume : .pass }
        if phase == .wheel { return .pass }
        if phase == .began || (!inContact && phase == .changed) {
            inContact = true
            consumeMomentum = false
            axis = enabled ? .waiting : .along
            startPage = page
            startPosition = page.position
            along = 0
            across = 0
        }
        guard inContact else { return .pass }
        if !enabled && axis == .across {
            axis = .along
            return .settle(startPage)
        }
        if !enabled { axis = .along }

        along += deltaAlong.isFinite ? deltaAlong : 0
        across += deltaAcross.isFinite ? deltaAcross : 0
        if axis == .waiting && max(abs(along), abs(across)) >= 5 {
            if abs(across) > abs(along) * 1.25 {
                axis = .across
                consumeMomentum = true
                startPosition = displayedPosition ?? startPage.position
            }
            else if abs(along) >= abs(across) { axis = .along }
        }
        let distance = max(36, min(220, travel))
        let position = max(0, min(1, startPosition + across / distance))
        if phase == .ended || phase == .cancelled {
            inContact = false
            guard axis == .across else { return .pass }
            let towardsOther = startPage == .apps ? across : -across
            return .settle(phase == .ended && towardsOther > 0 && abs(position - startPage.position) >= 0.40 ? startPage.other : startPage)
        }
        switch axis {
        case .across: return .preview(position)
        case .waiting, .along: return .pass
        }
    }
}
