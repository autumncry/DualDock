import Foundation
import CoreGraphics

/// One edge-dwell and leave-grace state per display, shared by all hiding conditions.
public struct DockVisibilityPolicy: Sendable {
    public private(set) var isVisible: Bool
    private var edgeEnteredAt: TimeInterval?
    private var lastEngagedAt: TimeInterval?
    private var wasFullscreen = false

    public init(initiallyVisible: Bool = true) { isVisible = initiallyVisible }

    @discardableResult
    public mutating func update(now: TimeInterval, fullscreen: Bool, autoHide: Bool,
                                maximized: Bool, autoHideDock: Bool = false, pointerAtEdge: Bool,
                                pointerInsideDock: Bool, interacting: Bool, holdsGroupInteraction: Bool = false) -> Bool {
        if fullscreen != wasFullscreen {
            wasFullscreen = fullscreen
            edgeEnteredAt = nil
            lastEngagedAt = nil
            // Entering another Space normally requires a fresh edge dwell.
            if fullscreen || autoHideDock { isVisible = false }
        }
        guard fullscreen || autoHideDock || (autoHide && maximized) else {
            isVisible = true
            edgeEnteredAt = nil
            lastEngagedAt = nil
            return true
        }
        // Opening a member can switch Spaces while the pointer still owns the
        // folder. Its Dock must stay with it, even after a Space reset.
        if holdsGroupInteraction || (isVisible && (interacting || pointerInsideDock || pointerAtEdge)) {
            isVisible = true
            lastEngagedAt = now
            edgeEnteredAt = nil
            return true
        }
        if isVisible, let lastEngagedAt, now - lastEngagedAt < 0.3 { return true }
        isVisible = false
        if pointerAtEdge {
            if edgeEnteredAt == nil { edgeEnteredAt = now }
            if now - (edgeEnteredAt ?? now) >= 0.12 {
                isVisible = true
                lastEngagedAt = now
                edgeEnteredAt = nil
            }
        } else {
            edgeEnteredAt = nil
        }
        return isVisible
    }

    private static let alignmentTolerance: CGFloat = 2
    private static let maximumTilingInset: CGFloat = 16

    /// Classifies a workspace-filling rectangle, not overlap with the Dock.
    /// Accept small frame rounding and symmetric native tiling margins. A
    /// full-sized window translated off an edge is still an ordinary window.
    public static func isMaximizedWindow(_ frame: CGRect, in visibleScreen: CGRect) -> Bool {
        guard valid(frame), valid(visibleScreen) else { return false }
        let left = frame.minX - visibleScreen.minX
        let right = visibleScreen.maxX - frame.maxX
        let bottom = frame.minY - visibleScreen.minY
        let top = visibleScreen.maxY - frame.maxY
        let insets = [left, right, bottom, top]
        guard insets.allSatisfy(\.isFinite) else { return false }
        if insets.allSatisfy({ abs($0) <= alignmentTolerance }) { return true }
        return insets.allSatisfy { $0 >= -alignmentTolerance && $0 <= maximumTilingInset }
            && abs(left - right) <= alignmentTolerance
            && abs(top - bottom) <= alignmentTolerance
    }

    /// A display can be filled by a single maximized window or by tiled
    /// rows/columns. A foreground inspector does not break a complete layout.
    public static func fillsWorkspace(_ frames: [CGRect], in visibleScreen: CGRect) -> Bool {
        guard valid(visibleScreen) else { return false }
        if frames.contains(where: { isMaximizedWindow($0, in: visibleScreen) }) { return true }

        let bounds = visibleScreen.insetBy(dx: -alignmentTolerance, dy: -alignmentTolerance)
        let tiles = frames.filter { valid($0) && bounds.contains($0) }
        guard tiles.count >= 2 else { return false }
        let rotatedWorkspace = transposed(visibleScreen)
        let horizontalBands = spanningBands(tiles, in: visibleScreen)
        if !spanningBands(horizontalBands.map(transposed), in: rotatedWorkspace).isEmpty { return true }
        let verticalBands = spanningBands(tiles.map(transposed), in: rotatedWorkspace)
        return !spanningBands(verticalBands.map(transposed), in: visibleScreen).isEmpty
    }

    private static func transposed(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minY, y: rect.minX, width: rect.height, height: rect.width)
    }

    /// Form full-width strips using only neighbours with aligned top and
    /// bottom edges. Tracking reachable ends handles background windows and
    /// duplicate frames without enumerating combinations of windows.
    private static func spanningBands(_ tiles: [CGRect], in workspace: CGRect) -> [CGRect] {
        let outerRange = -alignmentTolerance...maximumTilingInset
        let starters = tiles.filter { outerRange.contains($0.minX - workspace.minX) }
        guard !starters.isEmpty, tiles.contains(where: { outerRange.contains(workspace.maxX - $0.maxX) }) else { return [] }
        let ordered = tiles.sorted { $0.minX < $1.minX }
        var bands = [CGRect]()
        for first in starters {
            let inset = first.minX - workspace.minX
            let target = workspace.maxX - inset
            let maxGap = max(maximumTilingInset, 2 * inset + alignmentTolerance)
            var ends = Set([first.maxX])
            for next in ordered {
                if abs(next.maxY - first.maxY) > alignmentTolerance || abs(next.minY - first.minY) > alignmentTolerance { continue }
                if next.minX > first.minX && !ends.contains(next.maxX),
                   ends.contains(where: { (-alignmentTolerance...maxGap).contains(next.minX - $0) }) {
                    ends.insert(next.maxX)
                }
                if ends.contains(next.maxX), abs(next.maxX - target) <= alignmentTolerance,
                   outerRange.contains(workspace.maxX - next.maxX) {
                    let band = CGRect(x: first.minX, y: first.minY, width: next.maxX - first.minX, height: first.height)
                    if !bands.contains(band) { bands.append(band) }
                    break
                }
            }
        }
        return bands
    }

    /// Geometric diagnostic utility for overlap with the Dock backdrop.
    public static func isObstructed(_ backdrop: CGRect, by windows: [CGRect]) -> Bool {
        guard valid(backdrop) else { return false }
        return windows.contains { frame in
            guard valid(frame) else { return false }
            let overlap = backdrop.intersection(frame)
            return !overlap.isNull && overlap.width > 1 && overlap.height > 1 && overlap.width * overlap.height > 4
        }
    }

    /// At the top, the activation edge is below the menu bar / camera safe area.
    public static func activationRegion(backdrop: CGRect, edge: DockEdge,
                                        visibleScreen: CGRect, includingDockInset: Bool = false) -> CGRect {
        guard valid(backdrop), valid(visibleScreen) else { return .null }
        // The normal backdrop sits 8 pt inside the work area. Cover that short
        // approach to its nearest edge, but do not extend the trigger through
        // an obsolete frame while the window is being placed on a new Space.
        let gap: CGFloat
        switch edge {
        case .bottom: gap = backdrop.minY - visibleScreen.minY
        case .top: gap = visibleScreen.maxY - backdrop.maxY
        case .left: gap = backdrop.minX - visibleScreen.minX
        case .right: gap = visibleScreen.maxX - backdrop.maxX
        }
        let depth: CGFloat = 3 + (includingDockInset ? min(9, max(0, gap)) : 0)
        switch edge {
        case .bottom:
            return CGRect(x: backdrop.minX, y: visibleScreen.minY, width: backdrop.width, height: depth)
                .intersection(visibleScreen)
        case .top:
            return CGRect(x: backdrop.minX, y: visibleScreen.maxY - depth, width: backdrop.width, height: depth)
                .intersection(visibleScreen)
        case .left:
            return CGRect(x: visibleScreen.minX, y: backdrop.minY, width: depth, height: backdrop.height)
                .intersection(visibleScreen)
        case .right:
            return CGRect(x: visibleScreen.maxX - depth, y: backdrop.minY, width: depth, height: backdrop.height)
                .intersection(visibleScreen)
        }
    }

    private static func valid(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite && rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite
            && rect.width > 0 && rect.height > 0
    }
}
