import AppKit
import ApplicationServices
import DualDockCore

/// Identifies app-owned, noninteractive companions using AX evidence. An ordinary
/// second document, or an attribute that could not be read, never qualifies.
enum WindowCompanionInspector {
    typealias Identified = (id: CGWindowID, element: AXUIElement)

    static func byTarget(in windows: [Identified], allowed: () -> Bool = { true }) -> [CGWindowID: Set<CGWindowID>] {
        let typed = windows.compactMap { id, element -> (CGWindowID, AXUIElement, String)? in
            guard allowed() else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.12)
            guard let subrole = value(element, kAXSubroleAttribute) as? String,
                  subrole == kAXUnknownSubrole || subrole == kAXStandardWindowSubrole else { return nil }
            return (id, element, subrole)
        }
        guard typed.contains(where: { $0.2 == kAXUnknownSubrole }),
              typed.contains(where: { $0.2 == kAXStandardWindowSubrole }) else { return [:] }
        var metadata = typed.compactMap { id, element, subrole -> PreviewWindowPolicy.AccessibilityWindow? in
            guard allowed() else { return nil }
            return .init(windowID: id, frame: frame(element),
                         role: value(element, kAXRoleAttribute) as? String, subrole: subrole,
                         isMain: nil, isFocused: nil, isModal: nil, isMinimized: nil, hasWindowControls: nil)
        }
        let candidates = PreviewWindowPolicy.possibleCompanionOverlayIDs(in: metadata)
        for index in metadata.indices where candidates.contains(metadata[index].windowID) {
            let record = metadata[index]
            guard let element = typed.first(where: { $0.0 == record.windowID })?.1, allowed(),
                  value(element, kAXMainAttribute) as? Bool == false,
                  value(element, kAXFocusedAttribute) as? Bool == false,
                  value(element, kAXModalAttribute) as? Bool == false,
                  value(element, kAXMinimizedAttribute) as? Bool == false,
                  hasNoWindowControls(element), allowed() else { continue }
            metadata[index] = .init(windowID: record.windowID, frame: record.frame, role: record.role, subrole: record.subrole,
                                    isMain: false, isFocused: false, isModal: false, isMinimized: false, hasWindowControls: false)
        }
        return PreviewWindowPolicy.companionOverlayIDsByTarget(in: metadata)
    }

    /// Only compare candidates to the exact target's AX window, never to another
    /// standard window of the same process. Read the AX inventory only on demand.
    static func confirmed(for windowID: CGWindowID, pid: pid_t, candidates: Set<CGWindowID>,
                          windows: [AXUIElement]? = nil, allowed: () -> Bool = { true }) -> Set<CGWindowID> {
        guard !candidates.isEmpty, allowed() else { return [] }
        let inventory: [AXUIElement]
        if let windows {
            inventory = windows
        } else {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.12)
            guard let list = value(app, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
            inventory = list
        }
        let identified = inventory.compactMap { element -> Identified? in
            var actual: pid_t = 0
            guard allowed(), AXUIElementGetPid(element, &actual) == .success, actual == pid,
                  let id = ActivationWindowIdentity.windowID(element), id == windowID || candidates.contains(id) else { return nil }
            return (id, element)
        }
        return byTarget(in: identified, allowed: allowed)[windowID] ?? []
    }

    private static func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = value(element, kAXPositionAttribute), let size = value(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &dimensions)
        else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }

    private static func hasNoWindowControls(_ element: AXUIElement) -> Bool {
        for attribute in [kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute, "AXFullScreenButton"] {
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, attribute as CFString, &value) {
            case .noValue, .attributeUnsupported: continue
            case .success where value == nil: continue
            default: return false
            }
        }
        return true
    }
}
