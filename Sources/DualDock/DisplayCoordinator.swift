import AppKit
import Combine
import QuartzCore
import DualDockCore

@MainActor
protocol DockShelfToolsProviding: AnyObject {
    func makeSurface(on displayID: String, presentation: DockPresentation) -> DockShelfSurface
    func setShelfVisible(_ visible: Bool, on displayID: String)
    func keepsShelfOpen(on displayID: String) -> Bool
}

@MainActor
final class DisplayCoordinator {
    struct ApplicationActions {
        var launch: (AppReference) -> Void
        var cancelRecovery: () -> Void
    }

    struct PreviewActions {
        let capture: (AppReference) async -> WindowPreviewContent
        let activate: (WindowPreview, AppReference) async -> Bool
    }

    struct ScreenDock {
        let screen: NSScreen
        let displayID: String
        let panel: DockPanel
        let strip: DockStripView
    }
    let store: AppStore
    private let windowInteractions: WindowInteractionService
    private let previewActions: PreviewActions
    private let applicationActions: ApplicationActions
    private let presentsPanels: Bool
    private let pointer: () -> NSPoint
    private let tools: DockShelfToolsProviding?
    private let pageStateURL: URL?
    private var pages: [String: DockShelfPage]
    private var visibleToolDisplays: Set<String> = []
    var showSettings: (() -> Void)?
    private(set) var docks: [CGDirectDisplayID: ScreenDock] = [:]
    private var subscriptions = Set<AnyCancellable>()
    private var screenObserver: NSObjectProtocol?
    private var clickMonitor: Any?
    private var localClickMonitor: Any?
    private var poll: Timer?
    private var visibility: DockVisibilityController?
    private var visibilitySnapshot = DockVisibilityController.Snapshot(hidden: [], fullscreen: [])
    private var previewTask: Task<Void, Never>?
    private weak var previewSource: DockTile?
    private var previewGeneration = 0
    private var pendingPreviewScreen: CGDirectDisplayID?
    private let popupMotion = DockPopupMotion()
    private var previewPanel: DockPanel?
    private var groupPanel: DockPanel? {
        didSet {
            if let popupScreen { docks[popupScreen]?.strip.holdsMagnification = groupPanel != nil }
        }
    }
    private var openGroupID: UUID?
    private var popupScreen: CGDirectDisplayID?
    private var popupAnchor = NSRect.zero
    private var groupEdge: DockEdge = .bottom
    private var previewEdge: DockEdge = .bottom
    private var previewAnchor = NSRect.zero
    private enum OrganizationChange {
        case pin(String)
        case group(UUID, AppReference, CGPoint)
    }

    private struct OrganizationMotion {
        let screenID: CGDirectDisplayID
        let previousCenters: [String: CGPoint]
        let change: OrganizationChange
    }
    private var pendingOrganizationMotion: OrganizationMotion?
    private var geometryRefreshScheduled = false
    private var badgeRedrawScheduled = false
    private var indicatorRedrawScheduled = false
    private var pendingBadgeLabelChange = false
    private var renderedEntries: [DockEntry] = []
    private var renderedPinnedCount = 0
    private var renderedMode: DockMode?
    private var renderedShowBadges: Bool?
    private var renderedHideSystemDock: Bool?
    private var renderedRunningIDs = Set<String>()
    private var folderRedrawScheduled = false
    private var tileAppearanceNeedsRefresh = false
    private var stopped = false
    private var latestWindowIntent: UInt64 = 0
    private var previewActivation: Task<Void, Never>?
    private var replacingWindowIntent: UInt64 = 0
    private var groupOutsideSince: TimeInterval?
    private var previewOutsideSince: TimeInterval?
    private weak var displayedPreviewSource: DockTile?
    private var contextMenuScreen: CGDirectDisplayID?
    private var contextMenuTracking: Bool { contextMenuScreen != nil }
    private var menuTrackingObserver: MenuTrackingObserver?

    /// Hidden coordinators exercise the real update pipeline without presenting UI.
    init(store: AppStore, presentsPanels: Bool = true, windowInteractions: WindowInteractionService? = nil,
         applicationActions: ApplicationActions? = nil, tools: DockShelfToolsProviding? = nil,
         pageStateDirectory: URL? = nil, pointer: @escaping () -> NSPoint = { NSEvent.mouseLocation },
         previewActions: PreviewActions? = nil) {
        self.previewActions = previewActions ?? PreviewActions(
            capture: { await store.windows.previewContent(for: $0) },
            activate: { await store.windows.activate($0, for: $1) })
        self.pointer = pointer
        self.tools = tools
        self.pageStateURL = pageStateDirectory?.appendingPathComponent("dock-pages.json")
        if let url = self.pageStateURL, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([String: DockShelfPage].self, from: data) {
            self.pages = saved
        } else { self.pages = [:] }
        self.store = store
        self.windowInteractions = windowInteractions ?? WindowInteractionService()
        self.applicationActions = applicationActions ?? ApplicationActions(
            launch: { store.launch($0) }, cancelRecovery: { store.cancelPendingActivationRecovery() })
        self.presentsPanels = presentsPanels
        store.$configuration.removeDuplicates().dropFirst().sink { [weak self] next in
            guard let self else { return }
            // @Published emits the incoming value while the store still holds the old one.
            let previous = self.store.configuration
            if next.badgeScale != previous.badgeScale, next.showBadges { self.scheduleBadgeRedraw(labelsChanged: false) }
            if next.folderAppearance != previous.folderAppearance { self.scheduleFolderRedraw() }
            if next.runningIndicator != previous.runningIndicator { self.scheduleIndicatorRedraw() }
            if !next.matchesExceptTileArtwork(previous) { self.scheduleGeometryRefresh() }
        }.store(in: &subscriptions)
        store.$runningApps.dropFirst().sink { [weak self] _ in
            self?.tileAppearanceNeedsRefresh = true
            self?.scheduleGeometryRefresh()
        }.store(in: &subscriptions)
        store.$badgeLabels.dropFirst().sink { [weak self] _ in
            self?.scheduleBadgeRedraw(labelsChanged: true)
        }.store(in: &subscriptions)
        store.$nativeDockMetrics.dropFirst().sink { [weak self] _ in
            guard let self, self.store.configuration.adaptiveSizing else { return }
            self.scheduleGeometryRefresh()
        }.store(in: &subscriptions)
        store.$resizeRevision.dropFirst().sink { [weak self] _ in
            self?.scheduleGeometryRefresh()
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .dualDockLanguageDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.stopped else { return }
                self.dismissPopups()
                self.docks.values.forEach { $0.strip.refreshLanguage() }
            }.store(in: &subscriptions)
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshDisplays() }
        }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.dismissAfterOutsideClick()
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, !self.contextMenuTracking else { return event }
            if event.type == .keyDown {
                let point = self.pointer()
                if event.keyCode == 53, self.ownsGroupPointer(point) || self.ownsPreviewPointer(point) {
                    if self.previewPanel != nil { self.dismissPreview() } else { self.dismissPopups() }
                    return nil
                }
            } else if self.groupPanel != nil || self.previewPanel != nil {
                if let group = self.groupPanel, event.window === group { return event }
                if let preview = self.previewPanel, event.window === preview { return event }
                self.dismissAfterOutsideClick()
            } else if !self.docks.values.contains(where: { $0.panel === event.window }) {
                self.cancelPendingMenus()
                self.cancelPreviewRequest()
            }
            return event
        }
        visibility = DockVisibilityController(windows: store.windows,
            targets: { [weak self] in self?.visibilityTargets() ?? [] },
            autoHideWhenMaximized: { [weak self] in self?.store.configuration.autoHideWhenMaximized ?? false },
            autoHideDock: { [weak self] in self?.store.configuration.autoHideDock ?? false },
            pointer: pointer,
            apply: { [weak self] snapshot in self?.applyVisibility(snapshot) })
        refreshDisplays()
    }

    func refreshDisplays() {
        guard !stopped else { return }
        docks.values.forEach { $0.strip.cancelResize() }
        let allScreens = NSScreen.screens
        let info = DockDisplayInfo.current()
        store.updateDisplays(info)
        let screens = allScreens.filter { CGDisplayMirrorsDisplay(Self.id($0)) == kCGNullDirectDisplay }
        let entries = store.displayedEntries
        let valid = Set(screens.map(Self.id))
        // The main row may need new tiles when any transient app opens or quits.
        // Its folder panel remains a valid interaction with the same saved group.
        let retainedGroup = openGroupID.flatMap { id in entries.first { $0.id == id && $0.isGroup } }
        let retainsPanel = popupScreen.flatMap { id -> Bool? in
            guard valid.contains(id), let dock = docks[id], let retainedGroup,
                  let members = groupPanel?.contentView as? DockStripView else { return false }
            return dock.strip.page == .apps && groupEdge == store.presentation(for: dock.displayID).edge
                && members.tiles.flatMap(\.entry.apps) == retainedGroup.apps
        } ?? false
        // Running-app notifications can rebuild unrelated tiles while the user
        // is choosing a thumbnail. Rebind the same source rather than closing it.
        let retainedPreview = groupPanel == nil && previewPanel != nil && store.configuration.showPreviews
            ? displayedPreviewSource?.entry : nil
        let keepsStandalonePreview = popupScreen.map { id in
            guard valid.contains(id), let dock = docks[id], let retainedPreview,
                  let app = retainedPreview.apps.first else { return false }
            return dock.strip.page == .apps && previewEdge == store.presentation(for: dock.displayID).edge
                && entries.contains(retainedPreview) && store.isRunning(app)
        } ?? false
        if !retainsPanel && !keepsStandalonePreview { dismissPopups(animated: false) }
        else { cancelPreviewRequest() }
        for id in Array(docks.keys) where !valid.contains(id) {
            if let removed = docks.removeValue(forKey: id) {
                removed.strip.stopAnimations()
                removed.panel.close()
            }
        }
        for screen in screens {
            let id = Self.id(screen)
            guard let display = info.first(where: { $0.runtimeID == id }) else { continue }
            let presentation = store.presentation(for: display.id)
            let old = docks[id]
            let panel = old?.panel ?? DockPanel()
            // A shadow on the transparent canvas also outlines magnified icons.
            // Floating group/preview panels retain their own normal shadow.
            panel.hasShadow = false
            let strip = old?.strip ?? DockStripView()
            panel.title = "DualDock · \(screen.localizedName)"
            strip.pointerIsOccluded = { [weak self] point in
                self?.pointerIsOverPopup(point, includeGroup: true) ?? false
            }
            strip.settingsAction = { [weak self] in self?.dismissPopups(); self?.showSettings?() }
            if let tools, !strip.hasTools {
                strip.installTools(tools.makeSurface(on: display.id, presentation: presentation),
                                   initialPage: pages[display.id] ?? .apps)
                strip.canStartPaging = { [weak self] in self?.contextMenuTracking == false }
                strip.onPageMotionBegan = { [weak self] in
                    guard let self else { return }
                    if self.popupScreen == id || self.pendingPreviewScreen == id { self.dismissPopups() }
                    for case let exit as DockDeparturePanel in self.docks[id]?.panel.childWindows ?? [] {
                        exit.dismiss()
                    }
                }
                strip.onPageChanged = { [weak self] page in self?.setPage(page, for: display.id) }
            }
            strip.resizeInteractionAllowed = { [weak self] in
                guard let self else { return false }
                // Popups own only their covered region. Exposed edges must
                // remain reachable so the next resize can dismiss the popup.
                return !self.contextMenuTracking
            }
            strip.onResizeBegan = { [weak self] in self?.dismissPopups() }
            strip.onResizeChanged = { [weak self] value in self?.store.setResizePreview(value, for: display.id) }
            strip.onResizeEnded = { [weak self] value in
                guard let self else { return }
                if let value { self.store.commitManualResize(value, for: display.id) }
                else { self.store.setResizePreview(nil, for: display.id) }
            }
            strip.document.onDropAtEnd = { [weak self] info in self?.handleDrop(info, target: nil, groupID: nil, merge: false, after: false) ?? false }
            let offset = strip.presentation?.edge == presentation.edge ? strip.scrollOffset : 0
            _ = strip.populate(entries: entries, store: store, maxWidth: presentation.maximumLength,
                               presentation: presentation, preservingOffset: offset) { [weak self] tile in
                self?.configure(tile, on: screen, displayID: display.id, edge: presentation.edge)
            }
            panel.contentView = strip
            panel.placeDock(strip, in: placementBounds(for: screen), display: true)
            strip.updateMousePassthrough()
            docks[id] = ScreenDock(screen: screen, displayID: display.id, panel: panel, strip: strip)
            if retainsPanel, id == popupScreen, let dock = docks[id], let retainedGroup {
                groupPanel?.title = L("应用组 · \(retainedGroup.name)", "App Group · \(retainedGroup.name)")
                reanchorPopups(on: dock)
            } else if keepsStandalonePreview, id == popupScreen, let dock = docks[id], let retainedPreview {
                displayedPreviewSource = dock.strip.tiles.first { $0.entry.id == retainedPreview.id }
                reanchorPopups(on: dock)
            }
        }
        renderedEntries = entries
        renderedRunningIDs = Set(store.runningApps.map(\.id))
        renderedPinnedCount = store.pinnedCount
        renderedMode = store.configuration.mode
        renderedShowBadges = store.configuration.showBadges
        renderedHideSystemDock = store.configuration.hideSystemDock
        tileAppearanceNeedsRefresh = false
        visibility?.invalidate()
        refreshToolVisibility()
    }

    func togglePageForPointerDisplay() {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main
        guard let screen, let strip = docks[Self.id(screen)]?.strip, strip.hasTools,
              !strip.isResizing else { return }
        strip.setShelfPage(strip.page.other)
    }

    private func setPage(_ page: DockShelfPage, for displayID: String) {
        pages[displayID] = page
        if let url = pageStateURL {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try JSONEncoder().encode(pages).write(to: url, options: .atomic)
            } catch {
                store.notice = .init("未能保存此屏的工具页选择。", "Could not save the Dock page for this display.")
            }
        }
        refreshToolVisibility()
        visibility?.refresh(force: true)
    }

    private func refreshToolVisibility() {
        guard let tools else { return }
        let visible = Set(docks.values.compactMap { dock in
            dock.panel.isVisible && dock.strip.page == .tools ? dock.displayID : nil
        })
        for id in visibleToolDisplays.subtracting(visible) { tools.setShelfVisible(false, on: id) }
        for id in visible.subtracting(visibleToolDisplays) { tools.setShelfVisible(true, on: id) }
        visibleToolDisplays = visible
    }

    private func scheduleGeometryRefresh() {
        guard !stopped, !geometryRefreshScheduled else { return }
        geometryRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.geometryRefreshScheduled = false
            defer { self.finishOrganizationMotion() }
            // Configuration publishes before its assignment finishes. Read the
            // final value once on the next main-loop turn, coalescing a burst of
            // slider samples and the resize-preview/configuration handoff.
            let entries = self.store.displayedEntries
            let presentations = self.docks.mapValues { self.store.presentation(for: $0.displayID) }
            let structureChanged = self.renderedEntries != entries
                || self.renderedPinnedCount != self.store.pinnedCount
                || self.renderedMode != self.store.configuration.mode
                || self.renderedHideSystemDock != self.store.configuration.hideSystemDock
                || self.docks.contains { id, dock in
                    dock.strip.presentation?.edge != presentations[id]?.edge
                }
            // Capture before a rebuild so a departing transient app keeps its
            // previous screen position even if the content-sized Dock shrinks.
            let lifecycle = self.tileAppearanceNeedsRefresh
                ? self.captureLifecycle(runningIDs: Set(self.store.runningApps.map(\.id)),
                                        nextEntries: entries, structureChanged: structureChanged) : nil
            defer { if let lifecycle { self.finishLifecycle(lifecycle) } }
            if structureChanged {
                // Entry identity/order and edge changes require new callbacks;
                // real display topology changes still call refreshDisplays().
                self.refreshDisplays()
                return
            }
            let changedDocks = self.docks.filter { id, dock in dock.strip.presentation != presentations[id] }
            if !self.store.configuration.showPreviews { self.dismissPreview() }
            if let owner = self.popupScreen, changedDocks[owner] != nil { self.dismissPopups() }
            // Place the panels and their content in one transaction. Drawing is
            // left to AppKit's next display pass, rather than synchronously
            // forcing a display for every slider or pointer sample.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for (id, dock) in changedDocks {
                    guard self.store.displays.contains(where: { $0.id == dock.displayID }),
                          let presentation = presentations[id] else { continue }
                    _ = dock.strip.updatePresentation(presentation)
                    dock.panel.placeDock(dock.strip, in: self.placementBounds(for: dock.screen), display: false)
                    dock.strip.layoutSubtreeIfNeeded()
                    dock.strip.updateMousePassthrough()
                }
                CATransaction.commit()
            }
            if self.tileAppearanceNeedsRefresh || self.renderedShowBadges != self.store.configuration.showBadges {
                self.redrawBadges()
                self.tileAppearanceNeedsRefresh = false
                self.renderedShowBadges = self.store.configuration.showBadges
            }
            self.visibility?.refresh(force: true)
        }
    }

    private struct LifecycleChange {
        let started: Set<String>
        let stopped: Set<String>
        var centers: [CGDirectDisplayID: [String: CGPoint]] = [:]
        var departures: [CGDirectDisplayID: [DockDepartureImage]] = [:]
    }

    private func captureLifecycle(runningIDs ids: Set<String>, nextEntries: [DockEntry], structureChanged: Bool) -> LifecycleChange? {
        let started = ids.subtracting(renderedRunningIDs)
        let ended = renderedRunningIDs.subtracting(ids)
        renderedRunningIDs = ids
        guard !started.isEmpty || !ended.isEmpty,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              renderedMode == store.configuration.mode else { return nil }
        var change = LifecycleChange(started: started, stopped: ended)
        guard structureChanged else { return change }
        let remaining = Set(nextEntries.flatMap { $0.apps.map(\.id) })
        for (id, dock) in docks where dock.strip.page == .apps && dock.panel.isVisible && !dock.panel.isMiniaturized {
            change.centers[id] = [:]
            for tile in dock.strip.tiles {
                guard let center = tile.presentedIconCenterOnScreen else { continue }
                change.centers[id, default: [:]][tile.organizationMotionID] = center
                guard !tile.entry.isGroup, let app = tile.entry.apps.first, ended.contains(app.id),
                      !remaining.contains(app.id), let image = DockDepartureImage(tile: tile, app: app) else { continue }
                change.departures[id, default: []].append(image)
            }
        }
        return change
    }

    private func finishLifecycle(_ change: LifecycleChange) {
        for (id, dock) in docks where dock.strip.page == .apps && dock.panel.isVisible {
            // A quick relaunch replaces its fading image immediately.
            for case let exit as DockDeparturePanel in dock.panel.childWindows ?? [] where change.started.contains(exit.appID) {
                exit.dismiss()
            }
            for departure in change.departures[id] ?? [] {
                DockDeparturePanel(departure).present(above: dock.panel)
            }
            for tile in dock.strip.tiles {
                let previous = change.centers[id]?[tile.organizationMotionID]
                if let previous, tile.layer?.animation(forKey: "dock.reflow") == nil {
                    tile.animateReflow(from: previous, duration: 0.36)
                }
                animateRunningState(of: tile, change: change, edge: dock.strip.presentation?.edge ?? .bottom,
                                    inserted: change.centers[id] != nil && previous == nil)
            }
        }
        if let groupPanel, groupPanel.isVisible, let group = groupPanel.contentView as? DockStripView {
            for tile in group.tiles { animateRunningState(of: tile, change: change, edge: groupEdge, inserted: false) }
        }
    }

    private func animateRunningState(of tile: DockTile, change: LifecycleChange, edge: DockEdge, inserted: Bool) {
        guard let layer = tile.layer, tile.visibleRect.intersects(tile.visualIconBounds) else { return }
        if tile.entry.apps.contains(where: { change.started.contains($0.id) }) {
            // A gentle inward lift reads as a launch on every screen edge.
            let lift = min(8, tile.visualIconBounds.width * 0.14)
            let vector: CGPoint
            switch edge {
            case .bottom: vector = CGPoint(x: 0, y: lift)
            case .top: vector = CGPoint(x: 0, y: -lift)
            case .left: vector = CGPoint(x: lift, y: 0)
            case .right: vector = CGPoint(x: -lift, y: 0)
            }
            let movement = CAKeyframeAnimation(keyPath: "position")
            movement.isAdditive = true
            movement.values = [NSValue(point: .zero), NSValue(point: vector), NSValue(point: .zero)]
            movement.keyTimes = [0, 0.42, 1]
            movement.timingFunctions = [.init(name: .easeOut), .init(name: .easeInEaseOut)]
            let arrival = CAAnimationGroup()
            var animations: [CAAnimation] = [movement]
            movement.duration = 0.46
            if inserted {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.25
                fade.toValue = 1
                fade.duration = 0.32
                animations.append(fade)
            }
            arrival.animations = animations
            arrival.duration = movement.duration
            layer.add(arrival, forKey: "dock.runningState")
        } else if tile.entry.apps.contains(where: { change.stopped.contains($0.id) }) {
            // Pinned tiles stay present on quit. The running dot already reflects
            // the new state; lower the contrast briefly to mark that change.
            let settle = CAKeyframeAnimation(keyPath: "opacity")
            settle.values = [1, 0.63, 1]
            settle.keyTimes = [0, 0.36, 1]
            settle.timingFunctions = [.init(name: .easeInEaseOut), .init(name: .easeOut)]
            settle.duration = 0.34
            layer.add(settle, forKey: "dock.runningState")
        }
    }

    func resetMagnification() {
        dismissPopups()
        docks.values.forEach { $0.strip.resetMagnification() }
    }

    private func scheduleFolderRedraw() {
        guard !stopped, !folderRedrawScheduled else { return }
        folderRedrawScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.folderRedrawScheduled = false
            let bounds = DockFolderArtwork.contentBounds(for: self.store.configuration.folderAppearance.style)
            for (id, dock) in self.docks where dock.strip.refreshFolderArtwork(contentBounds: bounds) {
                let presentation = self.store.presentation(for: dock.displayID)
                _ = dock.strip.updatePresentation(presentation)
                dock.panel.placeDock(dock.strip, in: self.placementBounds(for: dock.screen), display: false)
                if self.popupScreen == id { self.reanchorPopups(on: dock) }
            }
        }
    }

    private func reanchorPopups(on dock: ScreenDock) {
        if let groupPanel, let source = dock.strip.tiles.first(where: { $0.entry.id == openGroupID }) {
            popupAnchor = tileRect(source)
            if let frame = groupFrame(size: groupPanel.frame.size, source: source, dock: dock, edge: groupEdge),
               frame != groupPanel.frame {
                groupPanel.setFrame(frame, display: false)
            }
        }
        if let previewPanel, let previewSource = displayedPreviewSource {
            if groupPanel == nil { popupAnchor = interactionRect(previewSource) }
            previewAnchor = tileRect(previewSource)
            // A thumbnail must stay under the pointer when a background app
            // starts and shifts the icon row on this display.
            if !previewPanel.frame.contains(pointer()) || !placementBounds(for: dock.screen).contains(previewPanel.frame) {
                previewPanel.setFrame(popupFrame(size: previewPanel.frame.size, anchor: previewAnchor,
                                                 screen: dock.screen, edge: previewEdge), display: false)
            }
        }
    }

    private func scheduleIndicatorRedraw() {
        guard !stopped, !indicatorRedrawScheduled else { return }
        indicatorRedrawScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.indicatorRedrawScheduled = false
            self.docks.values.forEach { $0.strip.tiles.forEach { $0.refreshRunningIndicator() } }
            (self.groupPanel?.contentView as? DockStripView)?.tiles.forEach { $0.refreshRunningIndicator() }
        }
    }

    private func scheduleBadgeRedraw(labelsChanged: Bool) {
        guard !stopped else { return }
        pendingBadgeLabelChange = pendingBadgeLabelChange || labelsChanged
        guard !badgeRedrawScheduled else { return }
        badgeRedrawScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.badgeRedrawScheduled = false
            self.redrawBadges(scaleOnly: !self.pendingBadgeLabelChange)
            self.pendingBadgeLabelChange = false
        }
    }

    private func redrawBadges(scaleOnly: Bool = false) {
        func refresh(_ tile: DockTile) {
            if scaleOnly { tile.refreshBadgeScale() }
            else { tile.refreshBadge() }
        }
        docks.values.forEach { dock in dock.strip.tiles.forEach(refresh) }
        (groupPanel?.contentView as? DockStripView)?.tiles.forEach(refresh)
        if groupPanel != nil, let popupScreen, let dock = docks[popupScreen] {
            reanchorPopups(on: dock)
        }
    }

    static func id(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        previewActivation?.cancel()
        windowInteractions.cancel()
        poll?.invalidate()
        visibility?.stop()
        visibility = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        subscriptions.removeAll()
        dismissPopups(animated: false)
        popupMotion.finish()
        docks.values.forEach { $0.strip.cancelResize(); $0.strip.stopAnimations(); $0.panel.close() }
        docks.removeAll()
        refreshToolVisibility()
    }

    private func configure(_ tile: DockTile, on screen: NSScreen, displayID: String, edge: DockEdge) {
        tile.menuEdge = edge
        tile.onContextMenuRequest = { [weak self] in self?.cancelPendingMenus() }
        tile.menuPlacementBounds = { [weak self] screen in self?.placementBounds(for: screen) ?? screen.visibleFrame }
        tile.onPress = { [weak self, weak tile] in
            guard let self, let tile else { return }
            if tile.groupID != nil, tile.window !== self.groupPanel { return }
            if tile.entry.isGroup { self.openGroup(tile, screen: screen, displayID: displayID, edge: edge) }
            else if let app = tile.entry.apps.first {
                if tile.window === self.groupPanel { self.dismissPreview() } else { self.dismissPopups() }
                let intent = self.beginWindowIntent()
                Task { [weak self] in
                    guard let self, !self.stopped, intent >= self.replacingWindowIntent else { return }
                    let result = await self.windowInteractions.toggle(for: app,
                        beforePerform: self.applicationActions.cancelRecovery)
                    guard !self.stopped else { return }
                    self.handleWindowResult(result, app: app, intent: intent)
                }
            }
        }
        tile.onHover = { [weak self, weak tile] inside in
            guard let self, let tile else { return }
            if inside { self.hover(tile, screen: screen, edge: edge) }
            else {
                // Monitors from different strips may report enter/leave in
                // either order. A stale main-strip leave must not cancel a
                // newer request from a member of the floating group.
                guard self.previewSource == nil || self.previewSource === tile else { return }
                if self.previewSource === tile { self.cancelPreviewRequest() }
            }
        }
        tile.menuProvider = { [weak self, weak tile] in
            guard let self, let tile else { return NSMenu() }
            self.dismissPreview()
            return self.menu(for: tile, on: Self.id(screen))
        }
        if !tile.entry.isGroup, let app = tile.entry.apps.first {
            tile.prepareMenu = { [weak self, weak tile] in
                guard let self, let tile, !self.stopped else { return nil }
                self.dismissPreview()
                let snapshot = await self.windowInteractions.list(for: app)
                guard !Task.isCancelled, !self.stopped else { return nil }
                return self.menu(for: tile, on: Self.id(screen), windows: snapshot)
            }
        }
        tile.onDrop = { [weak self, weak tile] info, merge, after in
            guard let tile else { return false }
            return self?.handleDrop(info, target: tile.entry, groupID: tile.groupID, merge: merge, after: after) ?? false
        }
    }

    private func tileRect(_ tile: DockTile) -> NSRect {
        tile.window?.convertToScreen(tile.convert(tile.visualIconBounds, to: nil)) ?? .zero
    }

    private func interactionRect(_ tile: DockTile) -> NSRect {
        let visible = tile.visibleRect.intersection(tile.bounds).intersection(tile.interactionBounds)
        guard !visible.isEmpty, let window = tile.window else { return .null }
        return window.convertToScreen(tile.convert(visible, to: nil))
    }

    private func openGroup(_ tile: DockTile, screen: NSScreen, displayID: String, edge: DockEdge) {
        let sameGroup = groupPanel != nil && openGroupID == tile.entry.id && popupScreen == Self.id(screen)
        dismissPopups()
        guard !sameGroup, let dock = docks[Self.id(screen)] else { return }
        let strip = DockStripView()
        strip.pointerIsOccluded = { [weak self] point in
            self?.pointerIsOverPopup(point, includeGroup: false) ?? false
        }
        let members = tile.entry.apps.map { DockEntry(name: $0.name, apps: [$0]) }
        let presentation = store.presentation(for: displayID, group: true)
        let maximum = CGSize(width: presentation.maximumLength, height: presentation.style.barThickness)
        guard let room = groupFrame(size: maximum, source: tile, dock: dock, edge: edge) else { return }
        // On a side Dock the group still scrolls horizontally. Size its viewport
        // to the inward room so the last member remains reachable.
        let size = strip.populate(entries: members, groupID: tile.entry.id, store: store,
                                  maxWidth: room.width, presentation: presentation) { [weak self] child in
            self?.configure(child, on: screen, displayID: displayID, edge: edge)
        }
        strip.document.onDropAtEnd = { [weak self] info in
            self?.handleDrop(info, target: nil, groupID: tile.entry.id, merge: true, after: true) ?? false
        }
        let panel = DockPanel()
        guard let frame = groupFrame(size: size, source: tile, dock: dock, edge: edge) else { return }
        openGroupID = tile.entry.id
        panel.title = L("应用组 · \(tile.entry.name)", "App Group · \(tile.entry.name)")
        panel.setFullscreenOverlay(visibilitySnapshot.fullscreen.contains(Self.id(screen)))
        panel.level = .popUpMenu
        panel.contentView = strip
        popupAnchor = tileRect(tile)
        groupEdge = edge
        popupScreen = Self.id(screen)
        panel.setFrame(frame, display: true)
        strip.updateMousePassthrough()
        groupPanel = panel
        if presentsPanels { popupMotion.open(panel, from: popupAnchor) }
        refreshMousePassthrough()
        startPopupTracking()
    }

    private func hover(_ tile: DockTile, screen: NSScreen, edge: DockEdge) {
        // A higher popup owns the pointer even if a lower transparent Dock
        // canvas also geometrically contains that screen coordinate.
        guard !pointerIsOverPopup(pointer(), includeGroup: tile.groupID == nil) else { return }
        cancelPreviewRequest()
        if displayedPreviewSource === tile, previewPanel != nil {
            previewOutsideSince = nil
            return
        }
        guard !tile.entry.isGroup, store.configuration.showPreviews,
              let app = tile.entry.apps.first, store.isRunning(app) else { return }
        // A diagonal path to the first or last thumbnail can briefly enter
        // a neighbouring icon. A new hover is a request, not a new panel.
        previewSource = tile
        let generation = previewGeneration
        pendingPreviewScreen = Self.id(screen)
        previewTask = Task { [weak self, weak tile] in
            do { try await Task.sleep(nanoseconds: 450_000_000) } catch { return }
            guard let self, let tile, !Task.isCancelled, generation == self.previewGeneration,
                  tile.window != nil, self.docks[Self.id(screen)]?.panel.isVisible == true,
                  self.interactionRect(tile).contains(self.pointer()),
                  !self.pointerIsOverPopup(self.pointer(), includeGroup: tile.groupID == nil) else { return }
            // Crossing a neighboring main-row icon on the way to a group
            // member is not an intent to dismiss the group. Reuse the preview
            // dwell, then retire the group before asynchronous capture starts.
            if tile.groupID == nil { self.closeGroupKeepingMainHover() }
            let previews = await self.previewActions.capture(app)
            guard !Task.isCancelled, generation == self.previewGeneration,
                  tile.window != nil,
                  self.docks[Self.id(screen)]?.panel.isVisible == true,
                  self.interactionRect(tile).contains(self.pointer()),
                  !self.pointerIsOverPopup(self.pointer(), includeGroup: tile.groupID == nil) else { return }
            self.pendingPreviewScreen = nil
            self.showPreview(previews, app: app, anchor: self.tileRect(tile), sourceRect: self.interactionRect(tile), screen: screen, edge: edge)
        }
    }

    private func showPreview(_ content: WindowPreviewContent, app: AppReference, anchor: NSRect, sourceRect: NSRect,
                             screen: NSScreen, edge: DockEdge, source: DockTile? = nil) {
        retirePreview()
        let available = placementBounds(for: screen)
        let maxWidth = min(screen.frame.width - 40, available.width - 24)
        let body: NSView
        let size: NSSize
        switch content {
        case .unavailable: return
        case .reopenApplication:
            guard maxWidth >= 64 else { return }
            size = NSSize(width: min(224, maxWidth), height: 72)
            let button = PreviewActivationButton(title: L("打开 \(app.name)", "Open \(app.name)"),
                target: self, action: #selector(openApplicationFromPreview(_:)))
            button.identifier = .init("DualDock.Preview.Reopen")
            button.bezelStyle = .rounded
            button.sizeToFit()
            button.frame = NSRect(x: 10, y: 8, width: min(button.frame.width, size.width - 20), height: button.frame.height)
            body = button
        case .noOpenWindows:
            guard maxWidth >= 64 else { return }
            size = NSSize(width: min(224, maxWidth), height: 58)
            let hint = NSTextField(labelWithString: L("当前没有打开的窗口", "No open windows"))
            hint.identifier = .init("DualDock.Preview.Empty")
            hint.font = .systemFont(ofSize: 12)
            hint.textColor = .secondaryLabelColor
            hint.frame = NSRect(x: 12, y: 8, width: size.width - 24, height: 18)
            body = hint
        case .thumbnails(let items):
            let visibleItems = items.filter { $0.image != nil }
            guard let layout = PreviewStripLayout(itemCount: visibleItems.count, maxWidth: maxWidth) else { return }
            size = NSSize(width: layout.panelWidth, height: 182)
            body = previewStrip(visibleItems, layout: layout, app: app)
        }
        let panel = DockPanel()
        panel.title = L("窗口预览 · \(app.name)", "Window Previews · \(app.name)")
        panel.setFullscreenOverlay(visibilitySnapshot.fullscreen.contains(Self.id(screen)))
        panel.level = .popUpMenu
        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true
        let title = NSTextField(labelWithString: app.name)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.frame = NSRect(x: 12, y: size.height - 32, width: size.width - 24, height: 20)
        background.addSubview(title)
        background.addSubview(body)
        background.frame.size = size
        panel.contentView = background
        // The group frame already contains its members. Keep its original
        // source anchor so the short transition bridge remains stable.
        if groupPanel == nil { popupAnchor = sourceRect }
        previewAnchor = anchor
        displayedPreviewSource = source ?? previewSource
        previewOutsideSince = nil
        previewEdge = edge
        popupScreen = Self.id(screen)
        panel.setFrame(popupFrame(size: size, anchor: anchor, screen: screen, edge: edge), display: true)
        previewPanel = panel
        startPopupTracking()
        if presentsPanels { popupMotion.open(panel, from: previewAnchor) }
        refreshMousePassthrough()
    }

    @objc private func openApplicationFromPreview(_ sender: NSButton) {
        guard !stopped, let panel = previewPanel, sender.window === panel,
              let app = displayedPreviewSource?.entry.apps.first else { return }
        beginWindowIntent(replacingQueuedActions: true)
        dismissPreview()
        applicationActions.launch(app)
    }

    private func previewStrip(_ visibleItems: [WindowPreview], layout: PreviewStripLayout, app: AppReference) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.scrollerStyle = .overlay
        let document = NSView()
        for (index, item) in visibleItems.enumerated() {
            guard let image = item.image else { continue }
            let x = layout.cardOrigins[index]
            let card = WindowPreviewCardView(title: item.title.isEmpty ? app.name : item.title,
                                             image: image, canClose: item.canClose)
            card.frame.origin = NSPoint(x: x, y: 0)
            card.onActivate = { [weak self, weak card] in
                guard let self, let card, let panel = self.previewPanel, card.window === panel else { return }
                let intent = self.beginWindowIntent(replacingQueuedActions: true)
                self.previewActivation = Task { [weak self, weak card] in
                    guard let self, !self.stopped, !Task.isCancelled else { return }
                    let activated = await self.previewActions.activate(item, app)
                    guard !Task.isCancelled, intent == self.latestWindowIntent, !self.stopped else { return }
                    if activated {
                        self.windowInteractions.remember(item, for: app)
                        // The selected window can come forward underneath this
                        // floating group. Its thumbnail still owns the pointer.
                        if let card, let panel = self.previewPanel, card.window === panel,
                           self.groupPanel == nil { self.dismissPreview() }
                    } else if let card, card.window === self.previewPanel {
                        await self.refreshAfterFailedSelection(item, app: app, card: card)
                    }
                    guard !Task.isCancelled, intent == self.latestWindowIntent else { return }
                    self.store.refreshPermissions()
                    self.previewActivation = nil
                }
            }
            card.onClose = { [weak self, weak card] in
                guard let self, let card, let panel = self.previewPanel, card.window === panel else { return }
                self.closePreview(item, app: app, card: card)
            }
            document.addSubview(card)
        }
        document.frame = NSRect(x: 0, y: 0, width: layout.documentWidth, height: 140)
        scroll.documentView = document
        scroll.frame = NSRect(x: layout.padding, y: 8, width: layout.viewportWidth, height: 140)
        return scroll
    }

    /// A window can close or move between capture and click. Refresh once in
    /// place, and leave any new target for the user to select explicitly.
    private func refreshAfterFailedSelection(_ item: WindowPreview, app: AppReference, card: WindowPreviewCardView) async {
        let content = await previewActions.capture(app)
        guard !Task.isCancelled, !stopped, let panel = previewPanel, card.window === panel,
              let source = displayedPreviewSource, let screenID = popupScreen, let dock = docks[screenID] else { return }
        switch content {
        case .unavailable:
            card.showIssue(L("暂时无法访问窗口", "Window unavailable"),
                detail: L("请检查 DualDock 的屏幕录制和辅助功能权限。", "Check DualDock’s Screen Recording and Accessibility permissions."))
        case .thumbnails(let items) where items.contains(where: {
            $0.windowID == item.windowID && $0.pid == item.pid && $0.processLaunchDate == item.processLaunchDate
        }):
            card.showIssue(L("窗口暂时无法前置", "Couldn’t bring window forward"),
                detail: L("应用未响应这次窗口切换。", "The app did not complete the window switch."))
        default:
            showPreview(content, app: app, anchor: tileRect(source), sourceRect: interactionRect(source),
                        screen: dock.screen, edge: previewEdge, source: source)
        }
    }

    private func closePreview(_ item: WindowPreview, app: AppReference, card: WindowPreviewCardView) {
        beginWindowIntent(replacingQueuedActions: true)
        let result = store.windows.close(item, for: app)
        store.refreshPermissions()
        guard let notice = result.notice else {
            dismissPreview()
            return
        }
        let summary = result == .permissionRequired
            ? L("需要辅助功能权限", "Accessibility access required")
            : L("无法关闭此窗口", "Can't close this window")
        card.showIssue(summary, detail: notice.text, disableClose: result != .failed)
    }

    private func popupFrame(size: NSSize, anchor: NSRect, screen: NSScreen, edge: DockEdge) -> NSRect {
        DockPopupPlacement.frame(size: size, anchor: anchor, edge: edge, visibleScreen: placementBounds(for: screen))
    }

    private func groupFrame(size: NSSize, source: DockTile, dock: ScreenDock, edge: DockEdge) -> NSRect? {
        let painted = source.paintedGroupBounds.intersection(source.visibleRect)
        guard !painted.isEmpty else { return nil }
        let folder = dock.panel.convertToScreen(source.convert(painted, to: nil))
        let bar = dock.panel.convertToScreen(dock.strip.convert(dock.strip.backdropFrame, to: nil))
        return DockPopupPlacement.groupFrame(size: size, folder: folder, dock: bar, edge: edge,
                                            visibleScreen: placementBounds(for: dock.screen))
    }

    private func placementBounds(for screen: NSScreen) -> NSRect {
        if visibilitySnapshot.fullscreen.contains(Self.id(screen)) {
            return DockVisibilityController.fullscreenBounds(for: screen)
        }
        return store.displays.first(where: { $0.runtimeID == Self.id(screen) })?.visibleFrame ?? screen.visibleFrame
    }

    private func pointerIsOverPopup(_ point: NSPoint, includeGroup: Bool) -> Bool {
        if let previewPanel, previewPanel.isVisible {
            if previewPanel.frame.contains(point) { return true }
            if DockPopupPlacement.bridge(source: previewAnchor, popup: previewPanel.frame, edge: previewEdge)?.contains(point) == true { return true }
        }
        if includeGroup, let groupPanel, groupPanel.isVisible {
            let frame = groupPanel.frame
            if frame.contains(point) { return true }
            if DockPopupPlacement.bridge(source: popupAnchor, popup: frame, edge: groupEdge)?.contains(point) == true { return true }
        }
        return false
    }

    private func refreshMousePassthrough() {
        docks.values.forEach { $0.strip.updateMousePassthrough(); $0.strip.refreshResizeCursors() }
        (groupPanel?.contentView as? DockStripView)?.updateMousePassthrough()
    }

    private func cancelPreviewRequest() {
        previewTask?.cancel()
        previewTask = nil
        previewSource = nil
        previewGeneration += 1
        pendingPreviewScreen = nil
    }

    private func dismissPreview() {
        cancelPreviewRequest()
        retirePreview()
    }

    private func retirePreview(animated: Bool = true) {
        if let panel = previewPanel {
            popupMotion.close(panel, to: previewAnchor, screen: popupScreen, animated: animated && presentsPanels)
        }
        previewPanel = nil
        displayedPreviewSource = nil
        previewOutsideSince = nil
        if groupPanel == nil { popupScreen = nil; stopPopupTracking() }
        refreshMousePassthrough()
    }

    private func cancelPendingMenus() {
        docks.values.forEach { $0.strip.tiles.forEach { $0.cancelPendingMenu() } }
        (groupPanel?.contentView as? DockStripView)?.tiles.forEach { $0.cancelPendingMenu() }
    }

    func dismissPopups(animated: Bool = true) {
        cancelPendingMenus()
        cancelPreviewRequest()
        retirePreview(animated: animated)
        retireGroup(animated: animated)
    }

    private func retireGroup(animated: Bool) {
        guard let panel = groupPanel else { return }
        if let strip = panel.contentView as? DockStripView {
            strip.pointerIsOccluded = { _ in true }
            strip.stopAnimations()
        }
        popupMotion.close(panel, to: popupAnchor, screen: popupScreen, animated: animated && presentsPanels)
        groupPanel = nil
        openGroupID = nil
        popupScreen = nil
        stopPopupTracking()
        refreshMousePassthrough()
    }

    private func closeGroupKeepingMainHover() {
        guard groupPanel != nil else { return }
        retirePreview()
        retireGroup(animated: true)
    }

    private func startPopupTracking() {
        guard poll == nil else { return }
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tick(pointer: self.pointer(), now: ProcessInfo.processInfo.systemUptime)
            }
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
    }

    private func stopPopupTracking() {
        poll?.invalidate()
        poll = nil
        groupOutsideSince = nil
        previewOutsideSince = nil
    }

    private func ownsPreviewPointer(_ point: CGPoint) -> Bool {
        guard let panel = previewPanel else { return false }
        let source = displayedPreviewSource.map(interactionRect) ?? previewAnchor
        return source.contains(point) || ownsPopupArea(point, panel: panel, anchor: previewAnchor, edge: previewEdge)
    }

    private func ownsGroupPointer(_ point: CGPoint) -> Bool {
        guard let panel = groupPanel, let id = popupScreen else { return false }
        if contextMenuScreen == id || panel.holdsContextMenu || (panel.contentView as? DockStripView)?.isInteracting == true {
            return true
        }
        if ownsPreviewPointer(point) || ownsPopupArea(point, panel: panel, anchor: popupAnchor, edge: groupEdge) { return true }
        guard let source = docks[id]?.strip.tiles.first(where: { $0.entry.id == openGroupID }) else { return false }
        return interactionRect(source).contains(point)
    }

    private func ownsPopupArea(_ point: CGPoint, panel: NSWindow, anchor: CGRect, edge: DockEdge) -> Bool {
        panel.frame.insetBy(dx: -3, dy: -3).contains(point) ||
            DockPopupPlacement.bridge(source: anchor, popup: panel.frame, edge: edge)?.contains(point) == true
    }

    private func dismissAfterOutsideClick() {
        guard !contextMenuTracking else { return }
        let point = pointer()
        if !ownsGroupPointer(point) && !ownsPreviewPointer(point) { dismissPopups() }
    }

    private func tick(pointer point: NSPoint, now: TimeInterval) {
        guard groupPanel != nil || previewPanel != nil else { stopPopupTracking(); return }
        if contextMenuTracking || NSEvent.pressedMouseButtons != 0 ||
            (groupPanel?.contentView as? DockStripView)?.isInteracting == true {
            groupOutsideSince = nil
            previewOutsideSince = nil
            return
        }
        let insideGroup = ownsGroupPointer(point)
        if previewPanel != nil, Self.leaveElapsed(inside: ownsPreviewPointer(point), now: now, since: &previewOutsideSince) {
            // Keep a different tile's pending capture alive when the old
            // thumbnail strip times out before the new hover's dwell completes.
            retirePreview()
        }
        if groupPanel != nil, Self.leaveElapsed(inside: insideGroup, now: now, since: &groupOutsideSince) {
            // The neighbouring main Dock tile may already be waiting for its
            // own hover preview. Closing the folder must not cancel that dwell.
            if let source = previewSource, source.groupID == nil, previewPanel == nil { closeGroupKeepingMainHover() }
            else { dismissPopups() }
        }
    }

    private static func leaveElapsed(inside: Bool, now: TimeInterval, since: inout TimeInterval?) -> Bool {
        if inside { since = nil; return false }
        if let since { return now - since >= 0.35 }
        since = now
        return false
    }

    private func visibilityTargets() -> [DockVisibilityController.Target] {
        let pointer = pointer()
        return docks.map { id, dock in
            let local = dock.strip.convert(dock.panel.convertPoint(fromScreen: pointer), from: nil)
            let popupOpen = popupScreen == id && (groupPanel?.isVisible == true || previewPanel?.isVisible == true)
            let workArea = store.displays.first { $0.runtimeID == id }?.visibleFrame ?? dock.screen.visibleFrame
            return .init(id: id, screen: dock.screen, visibleFrame: workArea,
                edge: dock.strip.layoutGeometry?.edge ?? .bottom,
                backdrop: dock.panel.convertToScreen(dock.strip.convert(dock.strip.backdropFrame, to: nil)),
                pointerInside: dock.panel.isVisible && dock.strip.containsInteractivePoint(local),
                interacting: dock.strip.isInteracting || popupOpen || contextMenuScreen == id
                    || tools?.keepsShelfOpen(on: dock.displayID) == true,
                holdsGroupInteraction: popupScreen == id && ownsGroupPointer(pointer))
        }
    }

    private func applyVisibility(_ snapshot: DockVisibilityController.Snapshot) {
        let previous = visibilitySnapshot
        visibilitySnapshot = snapshot
        if let popupScreen, previous.fullscreen.contains(popupScreen) != snapshot.fullscreen.contains(popupScreen),
           !ownsGroupPointer(pointer()) {
            dismissPopups(animated: false)
        }
        for (id, dock) in docks {
            let fullscreen = snapshot.fullscreen.contains(id)
            if snapshot.hidden.contains(id) {
                popupMotion.finish(on: id)
                for case let exit as DockDeparturePanel in dock.panel.childWindows ?? [] { exit.dismiss() }
                if dock.panel.isVisible { dock.strip.resetMagnification() }
                dock.strip.cancelPageMotion()
                dock.panel.orderOut(nil)
                dock.panel.setFullscreenOverlay(false)
                if popupScreen == id || pendingPreviewScreen == id { dismissPopups(animated: false) }
            } else {
                dock.panel.setFullscreenOverlay(fullscreen)
                if previous.fullscreen.contains(id) != fullscreen || previous.hidden.contains(id) {
                    dock.panel.placeDock(dock.strip, in: placementBounds(for: dock.screen), display: false)
                    if popupScreen == id, let groupPanel {
                        groupPanel.setFullscreenOverlay(fullscreen)
                        previewPanel?.setFullscreenOverlay(fullscreen)
                        reanchorPopups(on: dock)
                        if presentsPanels {
                            groupPanel.orderFrontRegardless()
                            previewPanel?.orderFrontRegardless()
                        }
                    }
                }
                if presentsPanels && !dock.panel.isVisible { dock.panel.orderFrontRegardless() }
                dock.strip.updateMousePassthrough()
            }
        }
        refreshToolVisibility()
    }

    private func organizationSource(window: NSWindow?) -> (CGDirectDisplayID, [String: CGPoint])? {
        guard let window, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return nil }
        let screenID = window === groupPanel ? popupScreen : docks.first(where: { $0.value.panel === window })?.key
        guard let screenID, let dock = docks[screenID] else { return nil }
        var centers: [String: CGPoint] = [:]
        for tile in dock.strip.tiles {
            centers[tile.organizationMotionID] = tile.presentedIconCenterOnScreen
        }
        return (screenID, centers)
    }

    private func finishOrganizationMotion() {
        guard let motion = pendingOrganizationMotion else { return }
        pendingOrganizationMotion = nil
        guard let strip = docks[motion.screenID]?.strip else { return }
        for tile in strip.tiles {
            var pin = false
            switch motion.change {
            case let .pin(appID):
                pin = !tile.entry.isGroup && tile.entry.apps.first?.id == appID
            case let .group(id, app, release) where tile.entry.id == id && tile.entry.apps.contains(where: { $0.id == app.id }):
                tile.animateDropIntoFolder(app, from: release)
            default: break
            }
            if let old = motion.previousCenters[tile.organizationMotionID] {
                tile.animateReflow(from: old, emphasizesPin: pin)
            }
        }
    }

    private func pin(_ app: AppReference, into groupID: UUID? = nil, from tile: DockTile?) {
        guard !stopped, !store.configuration.allAppIDs.contains(app.id) else { return }
        let source = organizationSource(window: tile?.window)
        let change: OrganizationChange?
        if let groupID {
            guard store.isRunning(app),
                  let index = store.configuration.entries.firstIndex(where: { $0.isGroup && $0.id == groupID })
            else { return }
            let origin = tile?.presentedIconCenterOnScreen
            store.update { $0.entries[index].apps.append(app) }
            change = origin.map { .group(groupID, app, $0) }
        } else {
            store.update { $0.insert([app]) }
            change = .pin(app.id)
        }
        if let (screenID, centers) = source, let change, store.configuration.allAppIDs.contains(app.id) {
            pendingOrganizationMotion = .init(screenID: screenID, previousCenters: centers, change: change)
        }
    }

    private func addGroupChoices(to menu: NSMenu, app: AppReference, tile: DockTile) {
        let groups = store.configuration.entries.filter(\.isGroup)
        guard !groups.isEmpty else { return }
        let title = L("加入应用组", "Add to App Group")
        let submenu = NSMenu(title: title)
        let names = Dictionary(grouping: groups, by: \.name)
        for (index, group) in groups.enumerated() {
            // Freshly created groups often share the same default name.
            let duplicateName = (names[group.name]?.count ?? 0) > 1
            let label = duplicateName ? "\(group.name) (\(index + 1))" : group.name
            let id = group.id
            submenu.addAction(label) { [weak self, weak tile] in self?.pin(app, into: id, from: tile) }
            if duplicateName { submenu.items.last?.toolTip = group.apps.map(\.name).joined(separator: ", ") }
        }
        let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
    }

    private func handleDrop(_ info: NSDraggingInfo, target: DockEntry?, groupID: UUID?, merge: Bool, after: Bool) -> Bool {
        guard store.configuration.mode == .standard else { return false }
        let payload = DockDrag.read(info)
        let external = (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).compactMap(AppStore.reference)
        if let payload, payload.appID == nil {
            guard groupID == nil else { return false }
            let before = insertionID(target: target, after: after)
            store.update { $0.moveEntry(id: payload.entryID, before: before) }
            return true
        }
        let known = store.configuration.entries.flatMap(\.apps) + store.runningApps
        let apps = payload?.appID.flatMap { id in known.first { $0.id == id }.map { [$0] } } ?? external
        guard !apps.isEmpty else { return false }
        let source = (groupID != nil || merge) ? organizationSource(window: info.draggingDestinationWindow) : nil
        let release = info.draggingDestinationWindow?.convertPoint(toScreen: info.draggingLocation)
        let oldEntries = store.configuration.entries
        var destinationGroup = groupID
        let before = insertionID(target: target, after: after)
        store.update { config in
            config.insert(apps)
            if let groupID {
                let members = config.entries.first { $0.id == groupID }?.apps ?? []
                let targetID = target?.apps.first?.id
                var memberBefore = targetID
                if after, let targetID, let index = members.firstIndex(where: { $0.id == targetID }) {
                    memberBefore = index + 1 < members.count ? members[index + 1].id : nil
                }
                for app in apps {
                    config.merge(appID: app.id, into: groupID, defaultGroupName: L("应用组", "App Group"))
                    config.moveMember(id: app.id, before: memberBefore, groupID: groupID)
                }
            } else if merge, let target {
                if !config.entries.contains(where: { $0.id == target.id }), let targetApp = target.apps.first { config.insert([targetApp]) }
                let targetID = config.entries.first { $0.id == target.id || (!target.isGroup && $0.apps.first?.id == target.apps.first?.id) }?.id
                destinationGroup = targetID
                if let targetID { for app in apps { config.merge(appID: app.id, into: targetID, defaultGroupName: L("应用组", "App Group")) } }
            } else {
                for app in apps {
                    config.moveAppOut(appID: app.id, before: before)
                    if let entry = config.entries.first(where: { !$0.isGroup && $0.apps.first?.id == app.id }) { config.moveEntry(id: entry.id, before: before) }
                }
            }
        }
        if let (screenID, centers) = source, let release, let id = destinationGroup,
           let group = store.configuration.entries.first(where: { $0.id == id && $0.isGroup }) {
            let previousMembers = Set((oldEntries.first { $0.id == id }?.apps ?? []).map(\.id))
            let droppedIDs = Set(apps.map(\.id))
            if let incoming = group.apps.first(where: { droppedIDs.contains($0.id) && !previousMembers.contains($0.id) }) {
                pendingOrganizationMotion = .init(screenID: screenID, previousCenters: centers,
                                                  change: .group(id, incoming, release))
            }
        }
        return true
    }

    private func insertionID(target: DockEntry?, after: Bool) -> UUID? {
        guard let target, let index = store.configuration.entries.firstIndex(where: { $0.id == target.id }) else { return nil }
        if !after { return target.id }
        return index + 1 < store.configuration.entries.count ? store.configuration.entries[index + 1].id : nil
    }

    @discardableResult
    private func beginWindowIntent(replacingQueuedActions: Bool = false) -> UInt64 {
        previewActivation?.cancel()
        previewActivation = nil
        latestWindowIntent &+= 1
        if replacingQueuedActions {
            replacingWindowIntent = latestWindowIntent
            windowInteractions.cancel()
        }
        applicationActions.cancelRecovery()
        return latestWindowIntent
    }

    private func handleWindowResult(_ result: WindowInteractionResult, app: AppReference, intent: UInt64) {
        // Real queued toggles still run in order. Only the newest user intent
        // may reopen an application or present a late error after that work.
        guard intent == latestWindowIntent else { return }
        switch result {
        case .handled, .targetUnavailable: break
        case .fallbackToApplication: applicationActions.launch(app)
        case .failure(let notice): store.notice = notice
        }
    }

    private func menu(for tile: DockTile, on screen: CGDirectDisplayID, windows: DockWindowListSnapshot? = nil) -> NSMenu {
        let menu = NSMenu()
        let observer = MenuTrackingObserver(
            opened: { [weak self] in self?.contextMenuScreen = screen },
            closed: { [weak self] in self?.contextMenuScreen = nil }
        )
        menuTrackingObserver = observer
        menu.delegate = observer
        if tile.entry.isGroup {
            menu.addAction(L("重命名应用组…", "Rename Group…")) { [weak self] in self?.rename(tile.entry) }
            menu.addAction(L("展开为独立应用", "Ungroup Apps")) { [weak self] in self?.store.update { $0.ungroup(id: tile.entry.id) } }
            menu.addAction(L("打开组内全部应用", "Open All Apps in Group")) { [weak self] in
                guard let self else { return }
                self.beginWindowIntent(replacingQueuedActions: true)
                tile.entry.apps.forEach { self.applicationActions.launch($0) }
            }
            menu.addItem(.separator())
            menu.addAction(L("移除应用组", "Remove Group")) { [weak self] in self?.store.update { $0.removeEntry(id: tile.entry.id) } }
        } else if let app = tile.entry.apps.first {
            if let windows, !windows.items.isEmpty {
                if windows.isHostedChoice {
                    let label = NSMenuItem(title: L("选择此图标控制的微信窗口", "Choose the WeChat window for this icon"),
                                           action:nil, keyEquivalent:"")
                    label.isEnabled = false
                    menu.addItem(label)
                }
                for item in windows.items {
                    let title = item.title + (item.isMinimized ? L("（已最小化）", " (Minimized)") : "")
                    menu.addAction(title) { [weak self, weak tile] in
                        guard let self else { return }
                        if let panel = self.groupPanel, tile?.window === panel { self.dismissPreview() }
                        else { self.dismissPopups() }
                        let intent = self.beginWindowIntent(replacingQueuedActions: true)
                        Task { [weak self] in
                            guard let self, !self.stopped, intent >= self.replacingWindowIntent else { return }
                            let result = await self.windowInteractions.select(item, for: app,
                                beforePerform: self.applicationActions.cancelRecovery)
                            guard !self.stopped else { return }
                            self.handleWindowResult(result, app: app, intent: intent)
                        }
                    }
                    menu.items.last?.state = item.id == windows.selectedID ? .on : .off
                }
                menu.addItem(.separator())
            }
            menu.addAction(L("打开 \(app.name)", "Open \(app.name)")) { [weak self] in
                guard let self else { return }
                self.beginWindowIntent(replacingQueuedActions: true)
                self.applicationActions.launch(app)
            }
            if store.configuration.allAppIDs.contains(app.id) {
                if tile.groupID != nil { menu.addAction(L("移出应用组", "Move Out of Group")) { [weak self] in self?.store.update { $0.moveAppOut(appID: app.id) } } }
                menu.addAction(L("从 DualDock 移除", "Remove from DualDock")) { [weak self] in self?.store.update { $0.removeApp(id: app.id) } }
            } else {
                menu.addAction(L("固定到 DualDock", "Pin to DualDock")) { [weak self, weak tile] in
                    self?.pin(app, from: tile)
                }
                addGroupChoices(to: menu, app: app, tile: tile)
            }
            menu.addAction(L("在 Finder 中显示", "Show in Finder")) { [weak self] in
                self?.beginWindowIntent(replacingQueuedActions: true)
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.path)])
            }
            if store.isRunning(app) {
                menu.addItem(.separator())
                menu.addAction(L("退出 \(app.name)", "Quit \(app.name)")) { [weak self] in
                    self?.beginWindowIntent(replacingQueuedActions: true)
                    self?.store.quit(app)
                }
            }
        }
        return menu
    }

    private func rename(_ entry: DockEntry) {
        dismissPopups()
        let alert = NSAlert()
        alert.messageText = L("应用组名称", "Group Name")
        let field = NSTextField(string: entry.name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: L("保存", "Save"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn { store.update { $0.renameGroup(id: entry.id, name: field.stringValue) } }
    }
}

@MainActor
private final class MenuTrackingObserver: NSObject, NSMenuDelegate {
    private let opened: () -> Void
    private let closed: () -> Void

    init(opened: @escaping () -> Void, closed: @escaping () -> Void) {
        self.opened = opened
        self.closed = closed
    }

    func menuWillOpen(_ menu: NSMenu) { opened() }
    func menuDidClose(_ menu: NSMenu) { closed() }
}

/// An app can occupy just the clipped end of a scrolled Dock. Capture only
/// that part of its image, using the locally cached icon instead of a screenshot.
@MainActor
private struct DockDepartureImage {
    let appID: String
    let image: NSImage
    let screenRect: NSRect
    let imageFrame: NSRect

    init?(tile: DockTile, app: AppReference) {
        guard let window = tile.window else { return nil }
        let icon = tile.visualIconBounds
        let visible = tile.visibleRect.intersection(icon)
        guard !visible.isEmpty, !visible.isNull else { return nil }
        appID = app.id
        image = tile.store.icon(for: app)
        screenRect = window.convertToScreen(tile.convert(visible, to: nil))
        imageFrame = icon.offsetBy(dx: -visible.minX, dy: -visible.minY)
    }
}

/// Transient icons can finish outside the shortened bar. A noninteractive
/// child stays at the old icon location and inherits its parent's visibility.
@MainActor
private final class DockDeparturePanel: NSPanel {
    let appID: String
    static let duration: CFTimeInterval = 0.34

    init(_ source: DockDepartureImage) {
        appID = source.appID
        super.init(contentRect: source.screenRect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        animationBehavior = .none
        isExcludedFromWindowsMenu = true
        let clip = NSView(frame: NSRect(origin: .zero, size: source.screenRect.size))
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        let icon = NSImageView(frame: source.imageFrame)
        icon.image = source.image
        icon.imageScaling = .scaleAxesIndependently
        icon.setAccessibilityElement(false)
        clip.addSubview(icon)
        contentView = clip
        setAccessibilityElement(false)
    }

    func present(above dock: NSPanel) {
        guard dock.isVisible, let layer = contentView?.layer else { return }
        level = dock.level
        collectionBehavior = dock.collectionBehavior
        dock.addChildWindow(self, ordered: .above)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = Self.duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in self?.dismiss() }
        }
        layer.opacity = 0
        layer.add(fade, forKey: "dock.departure")
        CATransaction.commit()
    }

    func dismiss() {
        parent?.removeChildWindow(self)
        close()
    }
}

/// Keep the final window frame (and therefore its mouse corridor) stable.
/// Only the contents move toward the source. Outgoing panels lose input
/// immediately and are individually retained until their fade is finished.
@MainActor
private final class DockPopupMotion {
    private struct Departure {
        let panel: DockPanel
        let screen: CGDirectDisplayID?
    }
    private var departures: [ObjectIdentifier: Departure] = [:]
    private let key = "dualdock.popup.transform"

    func open(_ panel: DockPanel, from source: CGRect) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let view = panel.contentView else {
            panel.orderFrontRegardless()
            return
        }
        view.wantsLayer = true
        let duration = 0.22
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        animate(panel, from: folded(panel, source: source, scale: 0.87), to: CATransform3DIdentity,
                duration: duration, timing: .easeOut)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    func close(_ panel: DockPanel, to source: CGRect, screen: CGDirectDisplayID?, animated: Bool) {
        panel.ignoresMouseEvents = true
        guard animated, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let layer = panel.contentView?.layer else {
            panel.close()
            return
        }
        let duration = 0.20
        let id = ObjectIdentifier(panel)
        departures[id] = Departure(panel: panel, screen: screen)
        animate(panel, from: layer.presentation()?.transform ?? layer.transform,
                to: folded(panel, source: source, scale: 0.62), duration: duration, timing: .easeIn)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in self?.departures.removeValue(forKey: id)?.panel.close() }
        }
    }

    func finish(on screen: CGDirectDisplayID? = nil) {
        for (id, departure) in departures where screen == nil || departure.screen == screen {
            departure.panel.close()
            departures[id] = nil
        }
    }

    private func folded(_ panel: DockPanel, source: CGRect, scale: CGFloat) -> CATransform3D {
        guard let view = panel.contentView, let layer = view.layer else { return CATransform3DIdentity }
        // NSView-backed layers may have a (0,0) anchor. Express the contraction
        // about the actual source point rather than assuming a centered layer.
        let sourcePoint = panel.convertPoint(fromScreen: CGPoint(x: source.midX, y: source.midY))
        let point = view.convertToLayer(view.convert(sourcePoint, from: nil))
        let pivot = CGPoint(x: layer.bounds.minX + layer.anchorPoint.x * layer.bounds.width,
                            y: layer.bounds.minY + layer.anchorPoint.y * layer.bounds.height)
        var transform = CATransform3DMakeScale(scale, scale, 1)
        transform.m41 = (point.x - pivot.x) * (1 - scale)
        transform.m42 = (point.y - pivot.y) * (1 - scale)
        return transform
    }

    private func animate(_ panel: DockPanel, from start: CATransform3D, to end: CATransform3D,
                         duration: TimeInterval, timing: CAMediaTimingFunctionName) {
        let motion = CABasicAnimation(keyPath: "transform")
        motion.fromValue = NSValue(caTransform3D: start)
        motion.toValue = NSValue(caTransform3D: end)
        motion.duration = duration
        motion.timingFunction = CAMediaTimingFunction(name: timing)
        motion.fillMode = .forwards
        motion.isRemovedOnCompletion = CATransform3DIsIdentity(end)
        panel.contentView?.layer?.add(motion, forKey: key)
    }
}
