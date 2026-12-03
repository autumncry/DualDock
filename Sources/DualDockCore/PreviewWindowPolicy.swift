import Foundation

public enum PreviewWindowPolicy {
    /// A compositor can retain the last image of a window the app ordered
    /// out. A missing AX target alone also occurs on inactive Spaces.
    public static func isRetainedSurface(isOnScreen: Bool, isActive: Bool, appIsHidden: Bool,
                                         hasAccessibleWindow: Bool?, assignedSpaces: Set<UInt64>?,
                                         currentSpaces: Set<UInt64>?) -> Bool {
        guard !isOnScreen, !isActive, !appIsHidden, hasAccessibleWindow == false,
              let assignedSpaces, let currentSpaces, !currentSpaces.isEmpty else { return false }
        return assignedSpaces.isSubset(of: currentSpaces)
    }

    public static func isBackgroundShellCandidate(isOnScreen: Bool, isActive: Bool, title: String?,
                                                   applicationNames: Set<String>, hasAccessibleWindow: Bool?) -> Bool {
        guard !isOnScreen, !isActive, hasAccessibleWindow == false,
              let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return false }
        // A title alone is never an identity. This is only eligibility for a
        // subsequent flat-image check of a hidden, AX-unmatched app shell.
        return applicationNames.contains {
            let name = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !name.isEmpty && name.caseInsensitiveCompare(title) == .orderedSame
        }
    }

    public struct AccessibilityWindow: Equatable, Sendable {
        public let windowID: UInt32
        public let frame: CGRect?
        public let role: String?
        public let subrole: String?
        public let isMain: Bool?
        public let isFocused: Bool?
        public let isModal: Bool?
        public let isMinimized: Bool?
        public let hasWindowControls: Bool?

        public init(windowID: UInt32, frame: CGRect?, role: String?, subrole: String?,
                    isMain: Bool?, isFocused: Bool?, isModal: Bool?, isMinimized: Bool?,
                    hasWindowControls: Bool?) {
            self.windowID = windowID
            self.frame = frame
            self.role = role
            self.subrole = subrole
            self.isMain = isMain
            self.isFocused = isFocused
            self.isModal = isModal
            self.isMinimized = isMinimized
            self.hasWindowControls = hasWindowControls
        }
    }

    /// The input is restricted to one process; titles and captured pixels are not identities.
    public static func companionOverlayIDs(in windows: [AccessibilityWindow]) -> Set<UInt32> {
        let candidates = possibleCompanionOverlayIDs(in: windows)
        return Set(windows.filter {
            candidates.contains($0.windowID) && $0.isMain == false && $0.isFocused == false
                && $0.isModal == false && $0.isMinimized == false && $0.hasWindowControls == false
        }.map(\.windowID))
    }

    /// Index each confirmed helper by the standard windows whose AX frame it
    /// actually follows. An overlay elsewhere in the same app still blocks.
    public static func companionOverlayIDsByTarget(in windows: [AccessibilityWindow]) -> [UInt32: Set<UInt32>] {
        let ids = companionOverlayIDs(in: windows)
        guard !ids.isEmpty else { return [:] }
        let overlays = windows.filter { ids.contains($0.windowID) }
        var result: [UInt32: Set<UInt32>] = [:]
        for window in windows where window.role == "AXWindow" && window.subrole == "AXStandardWindow" {
            guard let frame = window.frame else { continue }
            for overlay in overlays where overlay.frame.map({ coincident($0, frame) }) == true {
                result[window.windowID, default: []].insert(overlay.windowID)
            }
        }
        return result
    }

    /// Cheap structural pass, so native callers only inspect capabilities for a
    /// possible helper layer, not every normal application window.
    public static func possibleCompanionOverlayIDs(in windows: [AccessibilityWindow]) -> Set<UInt32> {
        let standard = windows.filter { $0.role == "AXWindow" && $0.subrole == "AXStandardWindow" }
        return Set(windows.filter { candidate in
            guard candidate.role == "AXWindow", candidate.subrole == "AXUnknown",
                  let frame = candidate.frame, valid(frame) else { return false }
            return standard.contains { sibling in
                guard sibling.windowID != candidate.windowID, let other = sibling.frame, valid(other) else { return false }
                return coincident(frame, other)
            }
        }.map(\.windowID))
    }

    public static func coincident(_ first: CGRect, _ second: CGRect) -> Bool {
        abs(first.minX - second.minX) <= 1 && abs(first.minY - second.minY) <= 1
            && abs(first.width - second.width) <= 1 && abs(first.height - second.height) <= 1
    }

    private static func valid(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite && frame.width.isFinite && frame.height.isFinite
            && frame.width > 0 && frame.height > 0
    }

    public static func shouldInclude(isOnScreen: Bool, title: String?, hasAccessibleWindow: Bool?) -> Bool {
        let hasTitle = !(title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
        // Unknown AX coverage must not hide a potentially valid window.
        return isOnScreen || hasTitle || hasAccessibleWindow != false
    }

    /// A failed reopen describes one specific window and moment. Current
    /// visibility, AX controls, changed Spaces, or expiry allow another try.
    public static func shouldSuppressAfterReopen(failureAge: TimeInterval?, isOnScreen: Bool,
                                                  isActive: Bool, confirmedNoAXTarget: Bool,
                                                  hasVisibleSibling: Bool, onCurrentSpace: Bool) -> Bool {
        guard let age = failureAge, age >= 0, age < 30 else { return false }
        return !isOnScreen && !isActive && confirmedNoAXTarget && hasVisibleSibling && onCurrentSpace
    }

    public static func availablePreviewIDs(
        orderedCandidates: [UInt32],
        validSnapshotIDs: Set<UInt32>,
        currentWindowIDs: Set<UInt32>
    ) -> [UInt32] {
        var seen: Set<UInt32> = []
        return orderedCandidates.filter { id in
            validSnapshotIDs.contains(id) && currentWindowIDs.contains(id)
                && seen.insert(id).inserted
        }
    }
}
