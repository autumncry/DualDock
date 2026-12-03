import AppKit
import DualDockCore

/// Coordinates visibility only; window placement and popup ownership stay with
/// DisplayCoordinator. The 100ms common-mode timer never performs AX queries.
@MainActor
final class DockVisibilityController {
    struct Snapshot: Equatable {
        let hidden: Set<CGDirectDisplayID>
        let fullscreen: Set<CGDirectDisplayID>
    }

    struct Target {
        let id: CGDirectDisplayID
        let screen: NSScreen
        let visibleFrame: CGRect
        let edge: DockEdge
        let backdrop: CGRect
        let pointerInside: Bool
        let interacting: Bool
        var holdsGroupInteraction = false
    }

    private let windows: WindowService
    private let targets: () -> [Target]
    private let autoHideWhenMaximized: () -> Bool
    private let autoHideDock: () -> Bool
    private let apply: (Snapshot) -> Void
    private let pointer: () -> NSPoint
    private let obstruction: WindowObstructionService
    private var workspaceCoverage: [CGDirectDisplayID: (area: CGRect, frames: [CGRect], filled: Bool)] = [:]
    private var states: [CGDirectDisplayID: DockVisibilityPolicy] = [:]
    private var knownSpaceIDs: [CGDirectDisplayID: UInt64] = [:]
    private var lastSnapshot = Snapshot(hidden: [], fullscreen: [])
    private var checkingMaximized = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var stopped = false

    init(windows: WindowService, targets: @escaping () -> [Target],
         autoHideWhenMaximized: @escaping () -> Bool, autoHideDock: @escaping () -> Bool,
         obstruction: WindowObstructionService? = nil,
         pointer: @escaping () -> NSPoint = { NSEvent.mouseLocation },
         apply: @escaping (Snapshot) -> Void) {
        self.windows = windows
        self.targets = targets
        self.autoHideWhenMaximized = autoHideWhenMaximized
        self.autoHideDock = autoHideDock
        self.obstruction = obstruction ?? WindowObstructionService()
        self.apply = apply
        self.pointer = pointer
        windows.onFullscreenStateChange = { [weak self] in self?.refresh() }
        self.obstruction.onUpdate = { [weak self] in self?.refresh() }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.invalidate(resetReveal: name == NSWorkspace.activeSpaceDidChangeNotification) }
            })
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func invalidate(resetReveal: Bool = false) {
        guard !stopped else { return }
        windows.invalidateFullscreenState()
        if checkingMaximized { obstruction.invalidate() }
        refresh(force: true, resetUnknownSpaces: resetReveal)
    }

    func refresh(force: Bool = false, resetUnknownSpaces: Bool = false) {
        guard !stopped else { return }
        let all = targets()
        let valid = Set(all.map(\.id))
        states = states.filter { valid.contains($0.key) }
        workspaceCoverage = workspaceCoverage.filter { valid.contains($0.key) }
        let fullscreen = windows.fullscreenDisplayIDs(screens: all.map(\.screen)).intersection(valid)
        // The native fullscreen read also supplies Space identities, so this
        // adds no WindowServer query. Detect changes on polls as well as events:
        // a poll may see the new Space before its workspace notification arrives.
        let currentSpaceIDs = windows.activeSpaceIDs.filter { valid.contains($0.key) }
        knownSpaceIDs = knownSpaceIDs.filter { valid.contains($0.key) }
        for id in valid {
            if let previous = knownSpaceIDs[id], let current = currentSpaceIDs[id] {
                if previous != current { states[id] = DockVisibilityPolicy(initiallyVisible: false) }
            } else if resetUnknownSpaces {
                // AX fallback has no Space identity. On a global Space event,
                // conservatively hide only unknown displays; known peers keep
                // their revealed Dock, menu, group, preview or drag interaction.
                states[id] = DockVisibilityPolicy(initiallyVisible: false)
            }
        }
        // Preserve the last known identity through a transient failed read so
        // a later successful read can still detect a fullscreen-to-fullscreen move.
        knownSpaceIDs.merge(currentSpaceIDs) { _, current in current }
        let alwaysHide = autoHideDock()
        let needsMaximizedFrames = !alwaysHide && autoHideWhenMaximized() && fullscreen != valid
        if checkingMaximized != needsMaximizedFrames {
            checkingMaximized = needsMaximizedFrames
            obstruction.invalidate(clear: true)
            workspaceCoverage.removeAll(keepingCapacity: true)
        }
        // Forced applies are also used by live resizing. Only the maximize-only
        // mode on a normal desktop needs scheduled window bounds reads.
        if needsMaximizedFrames { obstruction.refresh() }
        let pointer = pointer()
        let now = ProcessInfo.processInfo.systemUptime
        var next: Set<CGDirectDisplayID> = []
        for target in all {
            var state = states[target.id] ?? DockVisibilityPolicy(initiallyVisible: target.pointerInside || target.interacting)
            let isFullscreen = fullscreen.contains(target.id)
            let physical = Self.fullscreenBounds(for: target.screen)
            let desktopFilled = !isFullscreen && needsMaximizedFrames && fillsWorkspace(on: target)
            let activationBounds = isFullscreen ? physical : target.visibleFrame
            let edge = DockVisibilityPolicy.activationRegion(backdrop: target.backdrop, edge: target.edge,
                                                              visibleScreen: activationBounds,
                                                              includingDockInset: state.isVisible || (alwaysHide && !isFullscreen))
            // A visible system Dock may reserve part of the desktop. In ordinary
            // auto-hide mode accept the physical edge as well as the workspace edge.
            // The top hotspot stays under the menu bar and camera safe area.
            let physicalEdge = (alwaysHide || desktopFilled) && !isFullscreen && target.edge != .top && physical != activationBounds &&
                DockVisibilityPolicy.activationRegion(backdrop: target.backdrop, edge: target.edge,
                                                     visibleScreen: physical).contains(pointer)
            let visible = state.update(now: now, fullscreen: isFullscreen, autoHide: needsMaximizedFrames,
                maximized: desktopFilled,
                autoHideDock: alwaysHide, pointerAtEdge: edge.contains(pointer) || physicalEdge,
                pointerInsideDock: target.pointerInside, interacting: target.interacting,
                holdsGroupInteraction: target.holdsGroupInteraction)
            states[target.id] = state
            if !visible { next.insert(target.id) }
        }
        let snapshot = Snapshot(hidden: next, fullscreen: fullscreen)
        if force || snapshot != lastSnapshot {
            lastSnapshot = snapshot
            apply(snapshot)
        }
    }

    // The pointer timer runs even while the workspace is stationary. Recheck
    // the arrangement only when its window stack or usable screen area changes.
    private func fillsWorkspace(on target: Target) -> Bool {
        let frames = obstruction.frames
        if let cached = workspaceCoverage[target.id], cached.area == target.visibleFrame, cached.frames == frames {
            return cached.filled
        }
        let filled = DockVisibilityPolicy.fillsWorkspace(frames, in: target.visibleFrame)
        workspaceCoverage[target.id] = (target.visibleFrame, frames, filled)
        return filled
    }

    /// Fullscreen edge activation belongs to the physical display, not the
    /// normal desktop's Dock/menu-bar reservation. Respect the camera safe area.
    static func fullscreenBounds(for screen: NSScreen) -> CGRect {
        let frame = screen.frame
        let safe = screen.safeAreaInsets
        return CGRect(x: frame.minX + max(0, safe.left), y: frame.minY + max(0, safe.bottom),
                      width: max(1, frame.width - max(0, safe.left) - max(0, safe.right)),
                      height: max(1, frame.height - max(0, safe.top) - max(0, safe.bottom)))
    }

    func stop() {
        stopped = true
        timer?.invalidate()
        timer = nil
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
        windows.onFullscreenStateChange = nil
        windows.stopFullscreenMonitoring()
        obstruction.stop()
        workspaceCoverage.removeAll()
        states.removeAll()
        knownSpaceIDs.removeAll()
    }
}
