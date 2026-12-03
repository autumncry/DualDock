import AppKit
import DualDockCore

/// Real AppStore publications and DisplayCoordinator subscriptions; no visible
/// windows, posted input, user configuration, or system preference changes.
@main
struct DockCoordinatorRefreshChecks {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var config = DockConfiguration()
        config.showBadges = false
        config.showPreviews = false
        config.hideSystemDock = false
        config.dockWidth = 600
        config.entries = (0..<30).map {
            DockEntry(name: "Fixture", apps: [.init(id: "refresh.\($0)", name: "Fixture",
                path: "/System/Applications/Notes.app")])
        }
        try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("configuration.json"))
        var badgeReads = 0
        let badgeService = DockBadgeService(reader: { _ in
            .init(labels: ["resize.group.one": "99+"], status: .available)
        }, inputProvider: {
            badgeReads += 1
            return .init(applications: [], dockProcessID: nil, accessibilityTrusted: true)
        })
        let store = AppStore(directory: directory, runningAppsProvider: { [] }, badgeService: badgeService)
        store.stopBackgroundServices()
        let coordinator = DisplayCoordinator(store: store, presentsPanels: false)
        defer { coordinator.stop(); store.stopBackgroundServices() }
        var failures: [String] = []
        var checks = 0
        func check(_ value: Bool, _ message: String) {
            checks += 1
            if !value { failures.append(message) }
        }
        func drain() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.015)) }
        drain()
        guard let first = coordinator.docks.values.first else { fatalError("No attached screen for hidden fixture") }
        let retained = coordinator.docks.mapValues { $0.strip.tiles }
        var previous = retained
        var rebuilds = 0
        for dock in coordinator.docks.values {
            let geometry = dock.strip.layoutGeometry!
            dock.strip.scroll.contentView.scroll(to: geometry.scrollOrigin(forCanonicalOffset: 90,
                actualDocumentSize: dock.strip.document.frame.size,
                actualViewportSize: dock.strip.scroll.contentView.bounds.size))
        }
        let offsets = coordinator.docks.mapValues { $0.strip.scrollOffset }
        for step in 0..<24 {
            store.updateManualSizing(for: first.displayID) {
                $0.length = 620 + Double(step)
                $0.thickness = 70 + Double(step) * 0.25
                $0.iconSpacing = 8 + Double(step) * 0.1
            }
            drain()
            for (id, dock) in coordinator.docks {
                let sameTiles = zip(previous[id] ?? [], dock.strip.tiles).allSatisfy { $0 === $1 }
                if !sameTiles { rebuilds += 1 }
                previous[id] = dock.strip.tiles
                check(zip(retained[id] ?? [], dock.strip.tiles).allSatisfy { $0 === $1 },
                      "slider sample \(step) recreated tiles on display \(id)")
                check(abs(dock.strip.scrollOffset - (offsets[id] ?? -1)) < 0.001,
                      "slider sample \(step) reset manual scroll on display \(id)")
                let value = store.presentation(for: dock.displayID)
                check(abs(dock.strip.layoutGeometry!.bodyLength - value.fixedLength!) < 0.001,
                      "slider sample \(step) did not apply latest length")
                check(!dock.panel.isVisible, "fixture presented a window")
            }
        }
        print("Slider replay: 24 samples, \(coordinator.docks.count) displays, \(rebuilds) tile-row rebuilds")

        // Samples in the same main-loop turn must produce only the final geometry.
        var frameChanges = 0
        var frameTrace: [NSRect] = []
        first.strip.postsFrameChangedNotifications = true
        let frameObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
            object: first.strip, queue: nil) { notification in
                guard let view = notification.object as? NSView else { return }
                frameChanges += 1
                frameTrace.append(view.frame)
            }
        defer { NotificationCenter.default.removeObserver(frameObserver) }
        let beforeBurst = first.strip.layoutGeometry
        for step in 0..<40 {
            store.updateManualSizing(for: first.displayID) { $0.length = 700 + Double(step) }
        }
        check(first.strip.layoutGeometry == beforeBurst, "slider burst applied before coalescing")
        drain()
        // The content's exact geometry is followed by the enclosing integral
        // NSWindow frame. Both must belong to the final sample, not earlier
        // publications in the burst.
        check((1...2).contains(frameChanges), "40-sample burst produced \(frameChanges) strip frame changes")
        let finalCanvasWidth = first.strip.layoutGeometry!.canvasSize.width
        check(frameTrace.allSatisfy { abs($0.width - finalCanvasWidth) < 0.000001
              || abs($0.width - first.panel.frame.width) < 0.000001 }, "burst rendered an intermediate slider width")
        check(abs(first.strip.layoutGeometry!.bodyLength - 739) < 0.001, "burst did not apply final sample")
        print("Burst replay: 40 configuration publications, \(frameChanges) strip frame change(s)")

        // Exercise geometry changes with an armed resize gesture. A full
        // populate cancels this session and would drop subsequent drag input.
        let body = first.strip.backdropFrame
        let handle = CGPoint(x: body.midX, y: body.maxY - 1)
        let down = NSEvent.mouseEvent(with: .leftMouseDown,
            location: first.strip.convert(handle, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: first.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        first.strip.mouseDown(with: down)
        check(first.strip.isInteracting, "fixture did not arm a resize handle")
        let previewTiles = first.strip.tiles
        var draft = store.requestedManualSizing(for: first.displayID)
        for step in 0..<12 {
            draft.thickness = 82 + Double(step) * 0.25
            store.setResizePreview(draft, for: first.displayID)
            drain()
            check(first.strip.isInteracting, "preview sample \(step) canceled resize gesture")
            check(zip(previewTiles, first.strip.tiles).allSatisfy { $0 === $1 }, "preview rebuilt tiles")
            check(abs(first.strip.scrollOffset - offsets[DisplayCoordinator.id(first.screen)]!) < 0.001, "preview reset scroll")
        }
        first.strip.cancelResize()
        store.commitManualResize(draft, for: first.displayID)
        drain()
        check(zip(previewTiles, first.strip.tiles).allSatisfy { $0 === $1 }, "resize commit rebuilt tiles")

        // A screen edge changes callbacks as well as geometry, while subsequent
        // sizing updates on that edge must retain the new tiles and scroll.
        for edge in DockEdge.allCases {
            store.setEdge(edge, for: first.displayID)
            drain()
            let edgeTiles = first.strip.tiles
            check(first.strip.layoutGeometry!.edge == edge, "edge geometry stale")
            check(edgeTiles.allSatisfy { $0.menuEdge == edge }, "edge callbacks stale")
            let value = first.strip.layoutGeometry!
            first.strip.scroll.contentView.scroll(to: value.scrollOrigin(forCanonicalOffset: 75,
                actualDocumentSize: first.strip.document.frame.size,
                actualViewportSize: first.strip.scroll.contentView.bounds.size))
            store.updateManualSizing(for: first.displayID) { $0.length = 680 }
            drain()
            check(zip(edgeTiles, first.strip.tiles).allSatisfy { $0 === $1 }, "\(edge) geometry rebuilt tiles")
            check(abs(first.strip.scrollOffset - 75) < 0.001, "\(edge) geometry reset scroll")
            let display = store.displays.first { $0.id == first.displayID }!
            let fullscreen = coordinator.fixtureIsFullscreen(display.runtimeID)
            // Fullscreen uses the physical display's safe rectangle. An ordinary
            // desktop reserves space for the system Dock and menu bar.
            let safe = first.screen.safeAreaInsets
            let frame = first.screen.frame
            let fullscreenRect = CGRect(x: frame.minX + safe.left, y: frame.minY + safe.bottom,
                                        width: frame.width - safe.left - safe.right,
                                        height: frame.height - safe.bottom - safe.top)
            let usable = fullscreen ? fullscreenRect : display.visibleFrame
            let expected = first.strip.layoutGeometry!.panelFrame(in: usable)
            let actual = first.panel.frame
            check(actual.contains(expected)
                  && expected.minX - actual.minX < 1 && expected.minY - actual.minY < 1
                  && actual.maxX - expected.maxX < 1 && actual.maxY - expected.maxY < 1,
                  "\(edge) panel does not closely enclose the fractional geometry")
        }

        let beforeAddition = first.strip.tiles
        store.update { $0.insert([.init(id: "refresh.addition", name: "Extra", path: "/System/Applications/Notes.app")]) }
        drain()
        check(first.strip.tiles.count == beforeAddition.count + 1, "entry addition did not refresh content")
        check(first.strip.tiles.map(\.entry) == store.displayedEntries, "entry addition stale ordering")
        store.update { $0.mode = .runningOnly }
        drain()
        check(first.strip.tiles.map(\.entry) == store.displayedEntries, "running-only content stale")
        store.update { $0.mode = .standard }
        drain()
        check(first.strip.tiles.map(\.entry) == store.displayedEntries, "standard content stale")

        // Identical preview/commit geometry must not cancel the pointer's
        // current magnification or restart its animation at the base size.
        let tile = first.strip.tiles[2]
        let icon = tile.visualIconBounds
        let pointer = first.panel.convertPoint(toScreen: tile.convert(CGPoint(x: icon.midX, y: icon.midY), to: nil))
        first.strip.updatePointer(at: pointer, buttonsPressed: false, force: true)
        for tick in 1...120 {
            first.strip.advanceAnimation(at: Double(tick) / 120, pointer: pointer, buttonsPressed: false)
        }
        let magnified = first.strip.layoutGeometry!
        check(magnified.iconFrames.contains { $0.width > store.presentation(for: first.displayID).style.iconSize + 1 },
              "unchanged-presentation fixture did not magnify")
        _ = first.strip.updatePresentation(first.strip.presentation!)
        check(first.strip.layoutGeometry == magnified, "identical presentation reset pointer magnification")
        first.strip.stopAnimations()

        // A group opened after resizing must not disable exposed resize edges,
        // including edges on another display. Only the popup's covered area
        // owns the pointer; beginning another drag can dismiss the popup.
        let resizeGroup = DockEntry(name: "Resize group", apps: [
            .init(id: "resize.group.one", name: "One", path: "/System/Applications/Notes.app"),
            .init(id: "resize.group.two", name: "Two", path: "/System/Applications/Calendar.app")
        ], isGroup: true)
        store.update { $0.entries.insert(resizeGroup, at: 0) }
        drain()
        for automatic in [false, true] {
            store.setManualAutoLength(automatic, sourceDisplayID: first.displayID)
            for edge in DockEdge.allCases {
                for dock in coordinator.docks.values { store.setEdge(edge, for: dock.displayID) }
                drain()
                for dock in coordinator.docks.values {
                    for attempt in 0..<2 {
                        coordinator.dismissPopups()
                        var size = store.requestedManualSizing(for: dock.displayID)
                        size.thickness = 65 + Double(attempt) * 5
                        store.setResizePreview(size, for: dock.displayID)
                        drain()
                        store.commitManualResize(size, for: dock.displayID)
                        drain()
                        check(abs(dock.strip.layoutGeometry!.barThickness - size.thickness) < 0.001,
                              "resize preview/commit did not apply the requested height")
                        first.strip.tiles.first { $0.entry.id == resizeGroup.id }!.onPress?()
                        let strip = dock.strip
                        let body = strip.backdropFrame
                        let length = edge.isHorizontal ? body.width : body.height
                        let depth = edge.isHorizontal ? body.height : body.width
                        let axis = DockAxisTransform(edge: edge, length: length, thickness: depth)
                        let position = axis.pointToPhysical(CGPoint(x: length * 0.75, y: depth + 2))
                        let local = CGPoint(x: body.minX + position.x, y: body.minY + position.y)
                        let location = strip.convert(local, to: nil)
                        let pointer = dock.panel.convertPoint(toScreen: location)
                        strip.updatePointer(at: pointer, buttonsPressed: false, force: true)
                        let label = "\(edge), automatic=\(automatic), display=\(dock.displayID), attempt=\(attempt)"
                        check(!dock.panel.ignoresMouseEvents, "popup disabled exposed edge: \(label)")
                        check(strip.hitTest(location) === strip, "popup removed resize hit target: \(label)")
                        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location,
                            modifierFlags: [], timestamp: 0, windowNumber: dock.panel.windowNumber,
                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                        strip.mouseDown(with: down)
                        check(strip.isInteracting, "could not rearm resize with popup: \(label)")
                        strip.cancelResize()
                        check(!strip.isInteracting, "resize stayed armed after cancellation: \(label)")

                        // Exercise the view's boundary with an occluded pointer
                        // without showing a window or moving the desktop cursor.
                        let previousOcclusion = strip.pointerIsOccluded
                        strip.pointerIsOccluded = { $0 == pointer }
                        strip.updatePointer(at: pointer, buttonsPressed: false, force: true)
                        check(dock.panel.ignoresMouseEvents, "covered edge captured popup input: \(label)")
                        strip.mouseDown(with: down)
                        check(!strip.isInteracting, "covered edge armed a resize through popup: \(label)")
                        strip.cancelResize()
                        strip.pointerIsOccluded = previousOcclusion
                    }
                }
            }
        }
        coordinator.dismissPopups()
        store.update { $0.showBadges = true }
        drain()
        try checkOrganizationMotion(in: directory.appendingPathComponent("organization"), check: check)
        let physicalRows = coordinator.docks.count
        coordinator.ensureTwoBadgeTestRows()
        let earlierWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        first.strip.tiles.first { $0.entry.id == resizeGroup.id }!.onPress?()
        let newWindows = NSApp.windows.filter { !earlierWindows.contains(ObjectIdentifier($0)) }
        guard let groupStrip = newWindows.compactMap({ $0.contentView as? DockStripView }).first(where: {
            $0.tiles.first?.groupID == resizeGroup.id
        }) else { fatalError("No expanded badge group in fixture") }

        let rows = coordinator.docks.values.map(\.strip) + [groupStrip]
        let tilesBefore = rows.map { $0.tiles.map(ObjectIdentifier.init) }
        let geometryBefore = rows.map(\.layoutGeometry)
        let scrollBefore = rows.map(\.scrollOffset)
        let badgeTiles = rows.compactMap { $0.tiles.first(where: { store.badgeLabel(for: $0.entry) != nil }) }
        check(badgeTiles.count == rows.count, "Every screen and expanded group must contain one unread fixture")
        check(store.badgeLabel(for: resizeGroup) == "!" && store.badgeLabel(for: groupStrip.tiles[0].entry) == "99+",
              "Unread fixture did not expose both the numeric badge and group alert")
        check(coordinator.docks.count >= 2 && badgeTiles.allSatisfy { $0.badgeScale == 1 },
              "Badge fixture did not start with two rows at default size")
        let configURL = directory.appendingPathComponent("configuration.json")
        let oldFile = try Data(contentsOf: configURL)
        let readsBefore = badgeReads
        for index in 0..<80 {
            store.update { $0.badgeScale = 0.75 + 1.25 * Double(index) / 79 }
        }
        check(try Data(contentsOf: configURL) == oldFile, "Slider drag wrote config synchronously")
        drain()
        check(badgeTiles.allSatisfy { $0.badgeScale == 2 },
              "Badge scale did not update on every screen and the expanded group")
        check(rows.flatMap(\.tiles).filter { store.badgeLabel(for: $0.entry) == nil }.allSatisfy { $0.badgeScale == 1 },
              "Scale drag changed rendering state on tiles without unread badges")
        check(rows.map { $0.tiles.map(ObjectIdentifier.init) } == tilesBefore, "Badge resize rebuilt a row")
        check(rows.map(\.layoutGeometry) == geometryBefore && rows.map(\.scrollOffset) == scrollBefore,
              "Badge resize changed geometry or scroll position")
        check(groupStrip.window != nil && groupStrip.window?.contentView === groupStrip,
              "Badge resize removed the expanded group")
        check(badgeReads == readsBefore, "Badge resize unnecessarily re-read system labels")
        store.flushPendingSave()
        let saved = try JSONDecoder().decode(DockConfiguration.self, from: Data(contentsOf: configURL))
        check(saved.badgeScale == 2 && saved.showBadges, "Releasing slider did not persist the final scale")
        print("Badge replay: \(coordinator.docks.count) Dock rows (\(physicalRows) physical displays) + expanded group, 80 scale updates")
        store.update { $0.showBadges = false }
        store.update { $0.showBadges = true }
        check(store.configuration.badgeScale == 2, "Hiding badges reset the chosen scale")
        coordinator.dismissPopups()
        try checkFolderAppearance(coordinator: coordinator, directory: directory, check: check)
        check(coordinator.docks.values.allSatisfy { !$0.panel.isVisible }, "fixture presented a panel")
        let playback = DisplayCoordinator(store: store, presentsPanels: false)
        playback.checkLifecycleMotion(check)
        // Repeated shutdown must not remove an AppKit event monitor twice.
        playback.stop()
        try DisplayCoordinator.checkLifecycleNotifications(directory: directory.appendingPathComponent("lifecycle-notifications"), check: check)
        try DisplayCoordinator.checkGroupPointerLifecycle(in: directory.appendingPathComponent("group-pointer"), check: check)
        DisplayCoordinator.checkPopupMotion(check: check)
        try DisplayCoordinator.checkPreviewHandoff(in: directory.appendingPathComponent("preview-handoff"), check: check)
        try checkShelfPaging(directory: directory.appendingPathComponent("shelf-pages"), check: check)
        print("Coordinator refresh: \(checks) checks, \(failures.count) failures")
        failures.prefix(12).forEach { print("FAIL: \($0)") }
        if !failures.isEmpty { exit(1) }
    }
}

private extension DockCoordinatorRefreshChecks {
    @MainActor static func checkFolderAppearance(coordinator: DisplayCoordinator, directory: URL,
                                                check: (Bool, String) -> Void) throws {
        let store = coordinator.store
        let file = directory.appendingPathComponent("configuration.json")
        let entries = store.configuration.entries
        store.setAdaptiveSizing(false)
        store.updateCustomSizing(for: nil) {
            $0.lengthMode = .fixed
            $0.spacingPercent = 0
        }
        store.flushPendingSave()
        func drain() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.035)) }
        drain()
        let rows = coordinator.docks.values.map(\.strip)
        let identities = rows.map { $0.tiles.map(ObjectIdentifier.init) }
        let geometry = rows.map(\.layoutGeometry)
        let offsets = rows.map(\.scrollOffset)
        let fileBefore = try Data(contentsOf: file)
        let groupTiles = rows.flatMap(\.tiles).filter { $0.entry.isGroup }
        let groupIDs = Set(groupTiles.map(ObjectIdentifier.init))
        // Once AppKit has consumed a repaint, needsDisplay is false again.
        // Count the real setter calls on our hidden folder tiles during this burst.
        let selector = #selector(setter: NSView.needsDisplay)
        let originalMethod = class_getInstanceMethod(DockTile.self, selector)!
        let original = method_getImplementation(originalMethod)
        typealias SetDisplay = @convention(c) (AnyObject, Selector, Bool) -> Void
        let setDisplay = unsafeBitCast(original, to: SetDisplay.self)
        var invalidated: [ObjectIdentifier] = []
        let hook: @convention(block) (DockTile, Bool) -> Void = { tile, needed in
            if needed { invalidated.append(ObjectIdentifier(tile)) }
            setDisplay(tile, selector, needed)
        }
        let implementation = imp_implementationWithBlock(hook)
        class_replaceMethod(DockTile.self, selector, implementation, method_getTypeEncoding(originalMethod))
        defer {
            class_replaceMethod(DockTile.self, selector, original, method_getTypeEncoding(originalMethod))
            imp_removeBlock(implementation)
        }
        for index in 0..<80 {
            store.update {
                $0.folderAppearance.backgroundColor = DockFolderColor(red: 0.64, green: 0.24, blue: 0.9)
                $0.folderAppearance.backgroundOpacity = Double(index) / 100
            }
        }
        check(try Data(contentsOf: file) == fileBefore, "Opacity slider wrote the settings file synchronously")
        drain()
        check(rows.count >= 2 && groupIDs.count >= 2 && Set(invalidated) == groupIDs
              && invalidated.count == groupIDs.count,
              "Folder edits should invalidate exactly the group tiles once per burst: \(invalidated.count)/\(groupIDs.count)")
        check(rows.map(\.layoutGeometry) == geometry && rows.map(\.scrollOffset) == offsets,
              "Adjusting only the folder color or opacity changed the row geometry or scroll")
        guard let firstGroup = groupTiles.first(where: { $0.onPress != nil }) else { fatalError("Missing folder tile") }
        firstGroup.onPress?()
        let members = coordinator.fixtureCurrentGroup
        check(members != nil, "No open group before switching styles")
        for style in DockFolderStyle.allCases {
            store.update { $0.folderAppearance.style = style }
            drain()
            let sourceFrame = firstGroup.window?.convertToScreen(firstGroup.convert(firstGroup.visualIconBounds, to: nil))
            check(sourceFrame == coordinator.fixturePopupAnchor, "Open folder was left at the previous style’s anchor")
            for row in rows {
                let bounds = row.presentation?.style.contentBounds ?? []
                check(row.presentation?.style.spacingPercent == 0, "Expected a zero-gap optical row")
                for (index,tile) in row.tiles.enumerated() where tile.entry.isGroup {
                    check(bounds.indices.contains(index) && bounds[index] == DockFolderArtwork.contentBounds(for: style),
                          "Folder style did not update cached optical bounds on an existing row")
                }
            }
        }
        check(rows.map { $0.tiles.map(ObjectIdentifier.init) } == identities, "Folder appearance rebuilt the Dock")
        check(coordinator.fixtureCurrentGroup === members && members != nil, "Style change closed the open group")
        coordinator.dismissPopups()
        store.flushPendingSave()
        let saved = try JSONDecoder().decode(DockConfiguration.self, from: Data(contentsOf: file))
        check(saved.folderAppearance == DockFolderAppearance(style: .glass,
            backgroundColor: DockFolderColor(red: 0.64, green: 0.24, blue: 0.9), backgroundOpacity: 0.79),
              "Switching styles lost the saved tint or opacity")
        check(saved.entries == entries, "Changing the folder appearance edited group membership or order")
        print("Verified live color and opacity on two rows, five drawing bounds, saved appearance and intact groups")
    }
}

/// A real panel and scroll receiver with isolated settings and a synthetic
/// contact stream. The fixture never posts events to the user's desktop.
private final class FixtureShelfEvent: NSEvent {
    var contact: NSEvent.Phase = .began
    var inertia: NSEvent.Phase = []
    var pointer: NSPoint = .zero
    var x: CGFloat = 0
    var y: CGFloat = 0
    var natural = true
    override var type: NSEvent.EventType { .scrollWheel }
    override var phase: NSEvent.Phase { contact }
    override var momentumPhase: NSEvent.Phase { inertia }
    override var hasPreciseScrollingDeltas: Bool { true }
    override var isDirectionInvertedFromDevice: Bool { natural }
    override var scrollingDeltaX: CGFloat { x }
    override var scrollingDeltaY: CGFloat { y }
    override var locationInWindow: NSPoint { pointer }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
}

private extension DockCoordinatorRefreshChecks {
    @MainActor final class FixtureTools: DockShelfToolsProviding {
        var surfaces: [String:NSButton] = [:]
        var active: Set<String> = []
        func makeSurface(on displayID: String, presentation: DockPresentation) -> DockShelfSurface {
            let button = NSButton(title: "Fixture Tool", target: nil, action: nil)
            surfaces[displayID] = button
            return DockShelfSurface(view: button, update: { _, _ in })
        }
        func setShelfVisible(_ visible: Bool, on displayID: String) {
            if visible { active.insert(displayID) } else { active.remove(displayID) }
        }
        func keepsShelfOpen(on displayID: String) -> Bool { false }
    }

    @MainActor static func checkShelfPaging(directory: URL, check: (Bool, String) -> Void) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = DockConfiguration()
        configuration.showBadges = false
        configuration.showPreviews = false
        configuration.hideSystemDock = false
        configuration.entries = (0..<8).map { index in
            DockEntry(name:"Fixture", apps:[.init(id:"page." + String(index), name:"Notes", path:"/System/Applications/Notes.app")])
        }
        configuration.merge(appID: "page.1", into: configuration.entries[0].id)
        configuration.customSizing = .visualDefault
        try JSONEncoder().encode(configuration).write(to: directory.appendingPathComponent("configuration.json"))
        let store = AppStore(directory: directory, runningAppsProvider: { [] })
        store.stopBackgroundServices()
        let tools = FixtureTools()
        let coordinator = DisplayCoordinator(store: store, presentsPanels: false, tools: tools, pageStateDirectory: directory)
        defer { coordinator.stop() }
        guard let first = coordinator.docks.values.first, let button = tools.surfaces[first.displayID] else {
            fatalError("A fixture display is required")
        }
        let strip = first.strip
        let previousFrame = first.panel.frame
        let previousOffset = strip.scrollOffset
        let oldTiles = strip.tiles
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let event = FixtureShelfEvent()
        let inside = NSPoint(x: strip.backdropFrame.midX, y: strip.backdropFrame.midY)
        event.pointer = strip.convert(inside, to:nil)
        for (phase, delta): (NSEvent.Phase, CGFloat) in [(.began, -12), (.changed, -80), (.ended, 0)] {
            event.contact = phase
            if strip.presentation!.edge.isHorizontal { event.y = delta } else { event.x = delta }
            first.panel.sendEvent(event)
        }
        check(strip.page == .tools && strip.scroll.isHidden && !button.isHidden, "Cross-axis gesture did not expose tools")
        check(!coordinator.docks.values.contains { $0.displayID != first.displayID && $0.strip.page == .tools },
              "A gesture on one display changed another display")
        check(strip.hitTest(strip.superview?.convert(inside, from:strip) ?? inside) === button,
              "A hidden app tile intercepted a tool action")
        check(strip.tiles.map(ObjectIdentifier.init) == oldTiles.map(ObjectIdentifier.init) &&
              abs(strip.scrollOffset - previousOffset) < 0.01 && first.panel.frame == previousFrame,
              "Paging changed app layout, scroll position, or the window frame")
        event.contact = []; event.inertia = .changed; event.y = 100
        first.panel.sendEvent(event)
        check(strip.page == .tools, "Momentum flipped the page twice")
        check(NSWorkspace.shared.frontmostApplication?.processIdentifier == front, "Shelf paging changed app activation")
        check(tools.active.isEmpty, "Hidden tools subscribed their data providers")

        store.update { $0.folderAppearance.style = .glass }
        let groupIndex = strip.tiles.firstIndex(where: { $0.entry.isGroup })!
        let expectedBounds = DockFolderArtwork.contentBounds(for: .glass)
        let redrawDeadline = Date(timeIntervalSinceNow: 1)
        while strip.presentation?.style.contentBounds.dropFirst(groupIndex).first != expectedBounds
                && Date() < redrawDeadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        check(strip.presentation?.style.contentBounds.dropFirst(groupIndex).first == expectedBounds,
              "Changing folder style left the app page's group geometry stale")
        check(strip.page == .tools && strip.scroll.isHidden && !button.isHidden
              && strip.tiles.map(ObjectIdentifier.init) == oldTiles.map(ObjectIdentifier.init),
              "Changing folder style switched pages or rebuilt tiles beneath the tools shelf")

        coordinator.refreshDisplays()
        check(strip.page == .tools && strip.scroll.isHidden && tools.surfaces[first.displayID] === button,
              "Refreshing panels lost the page or recreated the tools host")
        let restoredTools = FixtureTools()
        let restored = DisplayCoordinator(store: store, presentsPanels: false, tools: restoredTools, pageStateDirectory: directory)
        defer { restored.stop() }
        let restoredStrip = restored.docks.values.first { $0.displayID == first.displayID }?.strip
        check(restoredStrip?.page == .tools, "Relaunch did not restore this display's page")
        restoredStrip?.setShelfPage(.apps, animated:false)
        check(restoredStrip?.scroll.isHidden == false, "App tiles were not restored")
        for edge in DockEdge.allCases {
            store.setEdge(edge, for:first.displayID)
            let deadline = Date(timeIntervalSinceNow: 1)
            while strip.presentation?.edge != edge && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            check(strip.presentation?.edge == edge, "Display setting was not applied before gesture replay")
            let body = strip.backdropFrame
            event.pointer = strip.convert(NSPoint(x:body.midX, y:body.midY), to:nil)
            event.inertia = []
            for natural in [false, true] {
                event.natural = natural
                func send(_ phase: NSEvent.Phase, cross: CGFloat, inertia: NSEvent.Phase = []) {
                    let delta = natural ? -cross : cross
                    event.contact = phase
                    event.inertia = inertia
                    event.x = edge.isHorizontal ? 0 : delta
                    event.y = edge.isHorizontal ? delta : 0
                    first.panel.sendEvent(event)
                }

                for sign: CGFloat in [1, -1] {
                    strip.setShelfPage(.apps, animated: false)
                    let label = "\(edge.rawValue), natural \(natural), direction \(sign)"
                    for expected: DockShelfPage in [.tools, .apps, .tools] {
                        send(.began, cross: 0)
                        send(.changed, cross: sign * 120)
                        send(.ended, cross: 0)
                        check(strip.page == expected, "Repeated cross-axis swipe should show \(expected) on " + label)
                        send([], cross: sign * 160, inertia: .changed)
                        send([], cross: sign * 20, inertia: .ended)
                        check(strip.page == expected, "Momentum changed the page on " + label)
                        check(strip.scroll.isHidden == (expected == .tools) && button.isHidden == (expected == .apps),
                              "Wrapped page has the wrong visible surface on " + label)
                    }
                    let saved = try JSONDecoder().decode([String: DockShelfPage].self,
                        from: Data(contentsOf: directory.appendingPathComponent("dock-pages.json")))
                    check(saved[first.displayID] == .tools, "Repeated gestures lost the saved logical page on " + label)
                    check(coordinator.docks.values.filter { $0.displayID != first.displayID }.allSatisfy { $0.strip.page == .apps },
                          "Cycling pages changed the other display on " + label)

                    send(.began, cross: sign * 90)
                    send(.changed, cross: -sign * 85)
                    send(.ended, cross: 0)
                    check(strip.page == .tools, "A swipe pulled back before release still committed on " + label)
                    send(.began, cross: sign * 120)
                    send(.cancelled, cross: 0)
                    check(strip.page == .tools, "A cancelled wrap still committed on " + label)
                }
                event.contact = .began
                event.inertia = []
                event.x = edge.isHorizontal ? 120 : 0
                event.y = edge.isHorizontal ? 0 : 120
                check(!strip.routeShelfScroll(event), "Paging intercepted long-axis scroll on " + edge.rawValue)
                event.contact = .ended
                _ = strip.routeShelfScroll(event)
            }
        }
        if let menuScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main,
           let menuDock = coordinator.docks[DisplayCoordinator.id(menuScreen)] {
            let original = menuDock.strip.page
            let peers = coordinator.docks.filter { $0.value.displayID != menuDock.displayID }.mapValues { $0.strip.page }
            coordinator.togglePageForPointerDisplay()
            check(menuDock.strip.page == original.other, "Menu bar command did not switch from the wrapped page")
            coordinator.togglePageForPointerDisplay()
            check(menuDock.strip.page == original, "Second menu bar command failed to return to the original page")
            check(peers.allSatisfy { coordinator.docks[$0.key]?.strip.page == $0.value },
                  "A menu-bar toggle changed a second display")
        }
        print("Verified bidirectional repeated gestures, independent displays, four edges, both scrolling preferences, momentum, rollback, menu toggles and restore")
    }
}

// Shares a source unit with DisplayCoordinator in this isolated executable.
private extension DisplayCoordinator {
    var fixtureCurrentGroup: DockStripView? { groupPanel?.contentView as? DockStripView }
    var fixturePopupAnchor: CGRect { popupAnchor }

    func fixtureIsFullscreen(_ screenID: CGDirectDisplayID) -> Bool {
        visibilitySnapshot.fullscreen.contains(screenID)
    }

    @MainActor static func checkPreviewHandoff(in directory: URL, check: (Bool, String) -> Void) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let apps = ["Notes", "Calendar", "Music"].map {
            AppReference(id: "handoff." + $0, name: $0, path: "/System/Applications/" + $0 + ".app")
        }
        var cfg = DockConfiguration()
        cfg.entries = []
        cfg.hideSystemDock = false
        cfg.showBadges = false
        cfg.showPreviews = true
        try JSONEncoder().encode(cfg).write(to: directory.appendingPathComponent("configuration.json"))
        let store = AppStore(directory: directory, runningAppsProvider: { apps },
                             permissionsProvider: { (false, false) }, managesSystemDock: false)
        var point = CGPoint.zero
        var activations: [CGWindowID] = []
        var captures: [String] = []
        let items = (1...3).map { n in
            WindowPreview(windowID: UInt32(n), pid: 0, title: String(n), image: NSImage(size: .init(width: 80, height: 60)), frame: .zero)
        }
        var freshContent = WindowPreviewContent.thumbnails(items)
        var activationSucceeds = true
        var opens: [String] = []
        let c = DisplayCoordinator(store: store, presentsPanels: false,
            applicationActions: .init(launch: { opens.append($0.id) }, cancelRecovery: {}),
            pointer: { point },
            previewActions: .init(capture: { app in captures.append(app.id); return freshContent },
                                  activate: { item, _ in activations.append(item.windowID); return activationSucceeds }))
        defer { c.stop(); store.stopBackgroundServices() }
        c.visibility?.stop()
        c.visibility = nil
        guard let dock = c.docks.values.first else { check(false, "Missing screen in preview replay"); return }
        dock.panel.alphaValue = 0
        dock.panel.orderBack(nil)
        func wait(_ seconds: TimeInterval, for condition: () -> Bool) {
            let deadline = Date(timeIntervalSinceNow: seconds)
            while !condition(), deadline.timeIntervalSinceNow > 0 {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
            }
        }
        for edge in DockEdge.allCases {
            store.setEdge(edge, for: dock.displayID)
            c.refreshDisplays()
            guard let source = dock.strip.tiles.first(where: { $0.entry.apps.first?.id == apps[1].id }),
                  let adjacent = dock.strip.tiles.first(where: { $0.entry.apps.first?.id == apps[0].id }) else {
                check(false, "Missing active-only tiles"); return
            }
            let anchor = c.tileRect(source)
            point = CGPoint(x: anchor.midX, y: anchor.midY)
            c.previewSource = source
            c.showPreview(.thumbnails(items), app: apps[1], anchor: anchor, sourceRect: c.interactionRect(source), screen: dock.screen, edge: edge)
            guard let panel = c.previewPanel else { check(false, "Missing three-window preview"); return }
            panel.alphaValue = 0
            panel.orderBack(nil)
            // A fast diagonal crosses the next tracking tile before reaching the strip.
            let neighbour = c.interactionRect(adjacent)
            point = CGPoint(x: neighbour.midX, y: neighbour.midY)
            source.onHover?(false)
            adjacent.onHover?(true)
            check(c.previewPanel === panel, "Crossing an adjacent icon immediately closed the preview on " + edge.rawValue)
            adjacent.onHover?(false)
            for x in [panel.frame.minX + 20, panel.frame.maxX - 20] {
                point = CGPoint(x: x, y: panel.frame.midY)
                c.tick(pointer: point, now: 1)
                c.tick(pointer: point, now: 3)
                check(c.previewPanel === panel, "A far thumbnail lost its original preview on " + edge.rawValue)
            }
            c.refreshDisplays()
            check(c.previewPanel === panel, "Rebuilding the running row retired the occupied preview on " + edge.rawValue)
            if let newSource = dock.strip.tiles.first(where: { $0.entry.apps.first?.id == apps[1].id }) {
                let rect = c.interactionRect(newSource)
                point = .init(x: rect.midX, y: rect.midY)
                newSource.onHover?(true)
                check(c.previewPanel === panel, "Returning to the same source destroyed its own preview")
            }
            point = CGPoint(x: panel.frame.maxX + 300, y: panel.frame.maxY + 300)
            c.tick(pointer: point, now: 4)
            c.tick(pointer: point, now: 5)
            check(c.previewPanel == nil, "Leaving the preview did not close it")
            c.dismissPopups()
        }

        // Run the actual dwell, capture and NSButton action. This also checks
        // that retiring one preview cannot cancel a neighbour's pending dwell.
        for index in [1, 0] {
            let tile = dock.strip.tiles[index]
            let rect = c.interactionRect(tile)
            point = .init(x: rect.midX, y: rect.midY)
            tile.onHover?(true)
            if index == 0 {
                c.tick(pointer: point, now: 10)
                c.tick(pointer: point, now: 10.4)
            }
            wait(1.5) { c.displayedPreviewSource === tile && c.previewPanel != nil }
            check(c.displayedPreviewSource === tile, "The new app's dwell or capture was cancelled while the old preview retired")
        }
        guard let preview = c.previewPanel, let content = preview.contentView,
              let scroll = content.subviews.compactMap({ $0 as? NSScrollView }).first,
              let card = scroll.documentView?.subviews.compactMap({ $0 as? WindowPreviewCardView }).last else {
            check(false, "Missing native thumbnail button after handoff")
            return
        }
        check(captures == [apps[1].id, apps[0].id], "Crossing a tile or returning to the source caused duplicate captures")
        card.thumbnailButton.performClick(nil)
        wait(0.25) { !activations.isEmpty }
        check(activations == [3], "Clicking the last thumbnail did not select its exact window")
        check(c.previewPanel == nil, "Successful selection did not dismiss the standalone preview")
        let source = dock.strip.tiles[0]
        let anchor = c.tileRect(source)
        c.showPreview(.noOpenWindows, app: apps[0], anchor: anchor, sourceRect: c.interactionRect(source),
                      screen: dock.screen, edge: .bottom)
        let hint = c.previewPanel?.contentView?.subviews.compactMap { $0 as? NSTextField }
            .first { $0.identifier?.rawValue == "DualDock.Preview.Empty" }
        check(hint?.stringValue == L("当前没有打开的窗口", "No open windows"), "Confirmed empty inventory did not show a hint")
        c.showPreview(.unavailable, app: apps[0], anchor: anchor, sourceRect: c.interactionRect(source),
                      screen: dock.screen, edge: .bottom)
        check(c.previewPanel == nil, "A failed capture incorrectly claimed there were no windows")
        // The user closes a window after its thumbnail has appeared. Refresh
        // the strip without guessing a replacement or forwarding a stale click.
        activationSucceeds = false
        freshContent = .thumbnails([items[1], items[2]])
        func currentCards() -> [WindowPreviewCardView] {
            let strip = c.previewPanel?.contentView?.subviews.compactMap { $0 as? NSScrollView }.first
            return strip?.documentView?.subviews.compactMap { $0 as? WindowPreviewCardView } ?? []
        }
        c.showPreview(.thumbnails(items), app: apps[0], anchor: anchor, sourceRect: c.interactionRect(source),
                      screen: dock.screen, edge: .bottom, source: source)
        currentCards().first?.thumbnailButton.performClick(nil)
        wait(0.5) { currentCards().count == 2 }
        check(currentCards().map { $0.titleLabel.stringValue } == ["2", "3"], "A stale thumbnail did not refresh the remaining windows")
        check(activations == [3, 1] && opens.isEmpty, "A stale click selected a different window or opened the app")

        // When only images retained by WindowServer remain, the next click
        // explicitly opens the app. It never claims to activate an old ID.
        freshContent = .reopenApplication
        let oldCard = currentCards().first
        oldCard?.thumbnailButton.performClick(nil)
        func reopenButton() -> NSButton? {
            c.previewPanel?.contentView?.subviews.compactMap { $0 as? NSButton }
                .first { $0.identifier?.rawValue == "DualDock.Preview.Reopen" }
        }
        wait(0.5) { reopenButton() != nil }
        check(reopenButton()?.title == L("打开 \(apps[0].name)", "Open \(apps[0].name)") && opens.isEmpty,
              "Missing explicit reopen action for retained images")
        oldCard?.thumbnailButton.performClick(nil)
        check(activations == [3, 1, 2], "A retired preview still accepted a selection")
        reopenButton()?.performClick(nil)
        check(opens == [apps[0].id] && c.previewPanel == nil, "Reopen action did not open just the selected app")
        print("Verified three-thumbnail diagonal handoff, rebuild, re-entry and genuine exit on all four edges")
    }

    @MainActor static func checkGroupPointerLifecycle(in directory: URL, check: (Bool, String) -> Void) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let first = AppReference(id: "group.pointer.member", name: "Member", path: "/System/Applications/Notes.app")
        let second = AppReference(id: "group.pointer.neighbor", name: "Neighbor", path: "/System/Applications/Calendar.app")
        let group = DockEntry(name: "One", apps: [first, second], isGroup: true)
        let other = DockEntry(name: "Two", apps: [second, first], isGroup: true)
        var config = DockConfiguration()
        config.entries = [group, DockEntry(name: second.name, apps: [second]), other]
        config.showBadges = false
        config.showPreviews = false
        config.hideSystemDock = false
        config.autoHideDock = true
        try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("configuration.json"))

        let store = AppStore(directory: directory, runningAppsProvider: { [first, second] },
                             permissionsProvider: { (false, false) }, managesSystemDock: false)
        var selected: [String] = []
        let windows = WindowInteractionService(environment: .init(read: { _ in .permissionDenied },
                                                                   perform: { _, _, _ in .unsupported }))
        var pointer = NSPoint.zero
        let coordinator = DisplayCoordinator(store: store, presentsPanels: false, windowInteractions: windows,
            applicationActions: .init(launch: { selected.append($0.id) }, cancelRecovery: {}), pointer: { pointer })
        defer { coordinator.stop(); store.stopBackgroundServices() }
        coordinator.poll?.invalidate()
        coordinator.visibility?.stop()
        coordinator.visibility = nil
        coordinator.ensureTwoBadgeTestRows()
        guard let dock = coordinator.docks.values.first(where: { $0.strip.tiles.first?.onPress != nil }),
              let source = dock.strip.tiles.first(where: { $0.entry.id == group.id }) else {
            check(false, "Missing source groups in pointer fixture")
            return
        }
        let screenID = Self.id(dock.screen)
        func center(_ r: NSRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
        func press(_ tile: DockTile) {
            let position = tile.convert(center(tile.interactionBounds), to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: position, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: tile.window!.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            }
            tile.mouseDown(with: event(.leftMouseDown))
            tile.mouseUp(with: event(.leftMouseUp))
        }
        func sample(_ at: CGPoint, _ time: TimeInterval) {
            pointer = at
            coordinator.tick(pointer: at, now: time)
        }
        func held() -> Set<CGDirectDisplayID> {
            Set(coordinator.visibilityTargets().filter(\.interacting).map(\.id))
        }
        pointer = center(coordinator.tileRect(source))
        source.onHover?(true)
        check(coordinator.groupPanel == nil, "Hover alone opened a group")
        press(source)
        guard let panel = coordinator.groupPanel, let strip = panel.contentView as? DockStripView,
              let member = strip.tiles.first else {
            check(false, "Clicking a group failed to open its members")
            return
        }
        // Exercise NSWindow.isVisible and the actual per-display auto-hide target without visible pixels.
        panel.alphaValue = 0
        panel.orderBack(nil)
        let anchor = coordinator.tileRect(source)
        let panelBody = panel.convertToScreen(strip.convert(strip.backdropFrame, to: nil))
        let corridor = CGPoint(x: anchor.midX, y: (anchor.maxY + panelBody.minY) / 2)
        let inside = center(coordinator.tileRect(member))
        let outside = CGPoint(x: max(panel.frame.maxX, anchor.maxX) + 100, y: panel.frame.midY)
        sample(corridor, 1)
        sample(corridor, 2)
        check(coordinator.groupPanel === panel && held() == [screenID], "Source-to-group corridor lost its own Dock")
        sample(inside, 3)
        press(member)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        check(selected == [first.id], "A physical click did not activate the member exactly once")
        check(coordinator.groupPanel === panel && held() == [screenID], "Activating a member closed the group or released auto-hide")
        sample(inside, 4)
        coordinator.dismissAfterOutsideClick()
        check(coordinator.groupPanel === panel, "Click monitor treated an app activation inside the folder as an outside click")
        coordinator.refreshDisplays()
        check(coordinator.groupPanel === panel, "A redundant display-parameters notification closed the group")

        let memberRect = coordinator.interactionRect(member)
        let preview = WindowPreview(windowID: 42, pid: 0, title: "Fixture", image: NSImage(size: NSSize(width: 50, height: 50)), frame: memberRect)
        coordinator.previewSource = member
        coordinator.showPreview(.thumbnails([preview]), app: first, anchor: coordinator.tileRect(member), sourceRect: memberRect,
                                screen: dock.screen, edge: .bottom)
        guard let previewWindow = coordinator.previewPanel else {
            check(false, "Fixture failed to open the group member preview")
            return
        }
        previewWindow.alphaValue = 0
        previewWindow.orderBack(nil)
        let previewPoint = center(previewWindow.frame)
        sample(previewPoint, 5)
        sample(previewPoint, 7)
        check(coordinator.groupPanel === panel && coordinator.previewPanel === previewWindow && held() == [screenID],
              "Member preview lost its parent folder or allowed the Dock to hide")
        sample(inside, 9)
        check(coordinator.groupPanel === panel, "Moving back from a preview dismissed the group")
        coordinator.dismissPreview()
        sample(inside, 9.5)
        check(coordinator.groupPanel === panel, "Stationary pointer over member did not keep group open")

        sample(outside, 10)
        sample(outside, 10.2)
        check(coordinator.groupPanel === panel && held() == [screenID], "A short pointer excursion released the group")
        sample(inside, 10.25)
        sample(inside, 12)
        check(coordinator.groupPanel === panel, "Re-entering the group did not cancel dismissal")
        sample(outside, 13)
        sample(outside, 13.6)
        check(coordinator.groupPanel == nil && held().isEmpty, "Sustained exit failed to release group and auto-hide")

        guard let currentSource = dock.strip.tiles.first(where: { $0.entry.id == group.id }),
              let currentSibling = dock.strip.tiles.first(where: { $0.entry.id == other.id }) else {
            check(false, "Screen refresh lost the saved groups")
            return
        }
        pointer = center(coordinator.tileRect(currentSource))
        press(currentSource)
        press(currentSource)
        check(coordinator.groupPanel == nil, "Clicking the originating folder twice did not close it")
        press(currentSource)
        pointer = center(coordinator.tileRect(currentSibling))
        press(currentSibling)
        check(coordinator.fixtureCurrentGroup?.tiles.first?.groupID == other.id,
              "Clicking another group did not switch directly to its members")
        coordinator.dismissPopups()
        print("Verified member mouse-up activation, source corridor, per-screen auto-hide, re-entry, sustained exit and group toggles")
    }

    @MainActor static func checkPopupMotion(check: (Bool, String) -> Void) {
        let left = NSScreen.screens.map(\.frame.minX).min() ?? 0
        let frame = CGRect(x: left - 1200, y: 100, width: 240, height: 130)
        let anchor = CGRect(x: frame.midX - 22, y: frame.minY - 53, width: 44, height: 44)
        func panel() -> DockPanel {
            let window = DockPanel()
            window.contentView = NSView(frame: CGRect(origin: .zero, size: frame.size))
            window.setFrame(frame, display: false)
            return window
        }
        let animator = DockPopupMotion()
        let first = panel(), second = panel()
        defer { animator.finish(); first.close(); second.close() }
        animator.open(first, from: anchor)
        check(first.frame == frame, "Opening a popup moved its hit target")
        let animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated {
            let motion = first.contentView?.layer?.animation(forKey: "dualdock.popup.transform") as? CABasicAnimation
            check(motion?.duration == 0.22 && (motion?.fromValue as? NSValue)?.caTransform3DValue.m11 ?? 1 < 1,
                  "Popup did not expand from its source")
        }
        animator.close(first, to: anchor, screen: 0, animated: true)
        check(first.ignoresMouseEvents, "An outgoing popup intercepted a click")
        animator.open(second, from: anchor)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.32))
        check(!first.isVisible && second.isVisible, "Old completion retired a replacement popup or leaked its own panel")
        animator.close(second, to: anchor, screen: 0, animated: true)
        animator.finish(on: 0)
        check(!second.isVisible, "Hiding a display left a departing popup visible")
    }

    func ensureTwoBadgeTestRows() {
        guard docks.count == 1, let first = docks.values.first else { return }
        let panel = DockPanel()
        let strip = DockStripView()
        let presentation = store.presentation(for: first.displayID)
        _ = strip.populate(entries: store.displayedEntries, store: store,
                           maxWidth: presentation.maximumLength, presentation: presentation) { _ in }
        panel.contentView = strip
        let fixtureID = DisplayCoordinator.id(first.screen) ^ 0x8000_0000
        docks[fixtureID] = ScreenDock(screen: first.screen, displayID: first.displayID, panel: panel, strip: strip)
    }
}

private extension DockCoordinatorRefreshChecks {
    @MainActor static func checkOrganizationMotion(in directory: URL, check: (Bool, String) -> Void) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let apps = ["Pinned", "Active One", "Active Two", "Active Three", "Active Four", "Active Five", "Active Six", "Active Seven"].map {
            AppReference(id: "motion." + $0, name: $0, path: "/System/Applications/Notes.app")
        }
        var config = DockConfiguration()
        config.showPreviews = false
        config.showBadges = false
        config.hideSystemDock = false
        config.entries = [DockEntry(name: apps[0].name, apps: [apps[0]])]
        try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("configuration.json"))
        let store = AppStore(directory: directory, runningAppsProvider: { Array(apps.dropFirst()) })
        store.stopBackgroundServices()
        let coordinator = DisplayCoordinator(store: store, presentsPanels: false)
        defer { coordinator.stop() }
        func drain(_ seconds: TimeInterval = 0.025) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
        drain()
        guard let dock = coordinator.docks.values.first else { fatalError("No organization fixture dock") }
        func tile(_ app: AppReference) -> DockTile {
            dock.strip.tiles.first { $0.entry.apps.contains(app) }!
        }
        let moving = tile(apps[2])
        let initialID = moving.entry.id
        let oldCenter = moving.presentedIconCenterOnScreen!
        guard let menu = moving.menuProvider?() else { fatalError("Missing real context menu") }
        let groupTitle = L("加入应用组", "Add to App Group")
        check(menu.item(withTitle: groupTitle) == nil, "An empty group submenu was offered")
        let pin = menu.indexOfItem(withTitle: L("固定到 DualDock", "Pin to DualDock"))
        guard pin >= 0 else { fatalError("Pin to DualDock is missing from the actual app menu") }
        menu.performActionForItem(at: pin)
        drain()
        let pinned = tile(apps[2])
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        check(store.configuration.allAppIDs.contains(apps[2].id) && initialID != pinned.entry.id,
              "Pin must persist a new entry identity")
        let motion = pinned.layer?.animation(forKey: "dock.reflow") as? CAKeyframeAnimation
        check(reduce ? motion == nil : motion?.duration == 0.42, "Pin feedback does not match motion preference")
        if !reduce {
            let modelCenter = dock.panel.convertPoint(toScreen: pinned.convert(
                NSPoint(x: pinned.visualIconBounds.midX, y: pinned.visualIconBounds.midY), to: nil))
            let startOffset = (motion?.values?.first as? NSValue)?.pointValue
            check(abs((startOffset?.x ?? .infinity) - (oldCenter.x - modelCenter.x)) < 0.001,
                  "Pinned icon did not start at its former running location")
            let modelFrame = pinned.frame
            CATransaction.flush()
            let early = pinned.presentedIconCenterOnScreen!
            drain(0.19)
            let middle = pinned.presentedIconCenterOnScreen!
            drain(0.30)
            let end = pinned.presentedIconCenterOnScreen!
            check(abs(early.x - end.x) > abs(middle.x - end.x) + 2 && abs(middle.x - end.x) > 1,
                  "Pinned artwork did not move smoothly across the divider")
            check(pinned.frame == modelFrame && end == modelCenter, "Pin motion shifted the settled layout")
            print("Pin position samples: \(early.x) → \(middle.x) → \(end.x)")
        }

        for (index, incoming) in [apps[1], apps[3]].enumerated() {
            let target = tile(apps[0])
            let release = target.convert(NSPoint(x: target.visualIconBounds.midX, y: target.visualIconBounds.midY), to: nil)
            let drag = try OrganizationFixtureDrag(window: dock.panel, point: release, tile: tile(incoming))
            check(target.draggingEntered(drag) == .move, "Dock tile rejected the incoming app")
            let dwellDeadline = Date(timeIntervalSinceNow: 1.5)
            while !target.mergeReady && Date() < dwellDeadline { drain(0.01) }
            check(target.mergeReady, "Center drop did not arm within the group dwell deadline")
            check(target.performDragOperation(drag), "Dropping after the group dwell failed")
            let rebuildDeadline = Date(timeIntervalSinceNow: 0.5)
            while !tile(apps[0]).entry.apps.contains(incoming) && Date() < rebuildDeadline { drain(0.005) }
            let folder = tile(apps[0])
            check(folder.entry.isGroup && folder.entry.apps.count == index + 2 && folder.entry.apps.contains(incoming),
                  "Creating or extending a group failed")
            let arrival = folder.layer?.sublayers?.first { $0.name == "dock.folderIncoming" }
            check(reduce ? arrival == nil : arrival?.animation(forKey: "dock.folderDrop")?.duration == 0.46,
                  "Accepted drop missing the incoming artwork or violates Reduce Motion")
            if !reduce, let arrival {
                CATransaction.flush()
                let early = arrival.presentation()?.transform.m11
                drain(0.17)
                let middle = arrival.presentation()?.transform.m11
                print("Folder shrink samples: \(early ?? -1) → \(middle ?? -1)")
                check((early ?? 0) > (middle ?? 1) + 0.05 && (middle ?? 0) > 0.31,
                      "Released artwork did not shrink between two compositor frames")
            }
            check(!dock.panel.isVisible, "Organization replay showed a test panel")
            drain(0.54)
            check(folder.layer?.sublayers?.contains { $0.name == "dock.folderIncoming" } != true,
                  "Transient artwork lingered after the drop completed")
        }
        store.update { $0.showPreviews.toggle() }
        drain()
        check(tile(apps[0]).layer?.sublayers?.contains { $0.name == "dock.folderIncoming" } != true,
              "Unrelated preferences replayed an old operation")
        tile(apps[0]).onPress?()
        guard let memberStrip = NSApp.windows.compactMap({ $0.contentView as? DockStripView })
            .first(where: { $0.tiles.first?.groupID == tile(apps[0]).entry.id }), let memberWindow = memberStrip.window
        else { fatalError("Missing expanded destination group") }
        let memberDrop = try OrganizationFixtureDrag(window: memberWindow, point: .zero, tile: tile(apps[5]))
        check(memberStrip.document.performDragOperation(memberDrop), "Drop into the open group was rejected")
        drain()
        check(tile(apps[0]).entry.apps.contains(apps[5]), "Expanded group did not keep the dropped app")
        let memberGhost = tile(apps[0]).layer?.sublayers?.first { $0.name == "dock.folderIncoming" }
        check((memberGhost != nil) == !reduce, "Closing the member panel lost the destination feedback")
        let staleMenu = tile(apps[4]).menuProvider?()
        let oldEntry = store.configuration.entries.first!
        store.update { $0.renameGroup(id: oldEntry.id, name: "Renamed group") }
        drain()
        if let staleMenu, let item = staleMenu.item(withTitle: L("固定到 DualDock", "Pin to DualDock")) {
            staleMenu.performActionForItem(at: staleMenu.index(of: item))
        }
        check(store.configuration.allAppIDs.contains(apps[4].id),
              "Refreshing the source tile while its menu is open prevented pinning the app")
        // Two identically named groups must remain selectable by their stable IDs,
        // even if their names/order change while the native menu is open.
        let sibling = DockEntry(name: oldEntry.name, apps: [], isGroup: true)
        store.update {
            $0.renameGroup(id: oldEntry.id, name: sibling.name)
            $0.entries.append(sibling)
        }
        drain()
        guard let choices = tile(apps[6]).menuProvider?()?.item(withTitle: groupTitle)?.submenu,
              choices.items.count == 2 else {
            check(false, "Unpinned running app did not list both destination groups")
            return
        }
        check(Set(choices.items.map(\.title)).count == 2, "Identically named groups were indistinguishable")
        store.update {
            $0.renameGroup(id: sibling.id, name: "Renamed destination")
            $0.moveEntry(id: sibling.id, before: oldEntry.id)
        }
        drain()
        choices.performActionForItem(at: 1)
        check(store.configuration.entries.first?.id == sibling.id && store.configuration.entries.first?.apps == [apps[6]],
              "A stale group index or name selected the wrong destination")
        check(!store.displayedEntries.contains { !$0.isGroup && $0.apps.contains(apps[6]) },
              "New member remained duplicated as an active or standalone pin")
        choices.performActionForItem(at: 0)
        check(store.configuration.entries.first?.apps == [apps[6]], "Stale menu moved an already pinned member")
        let saved = try JSONDecoder().decode(DockConfiguration.self,
            from: Data(contentsOf: directory.appendingPathComponent("configuration.json")))
        check(saved.entries == store.configuration.entries, "Group choice was not persisted atomically")
        store.update { $0.mode = .runningOnly }
        drain()
        let runningOrder = store.displayedEntries
        guard let runningChoices = tile(apps[7]).menuProvider?()?.item(withTitle: groupTitle)?.submenu,
              runningChoices.items.count == 2 else {
            check(false, "Running-only display lost its saved destination groups")
            return
        }
        store.update { $0.removeEntry(id: sibling.id) }
        let afterRemoval = store.configuration.entries
        runningChoices.performActionForItem(at: 0)
        check(store.configuration.entries == afterRemoval, "Choosing a deleted group created an orphaned pin")
        let previousMembers = store.configuration.entries.first { $0.id == oldEntry.id }!.apps
        runningChoices.performActionForItem(at: 1)
        check(store.displayedEntries == runningOrder, "Group selection changed the running-only layout")
        store.update { $0.mode = .standard }
        check(store.displayedEntries.first { $0.id == oldEntry.id }?.apps == previousMembers + [apps[7]],
              "Switching back to standard mode lost the appended member or reordered its peers")
        print("Verified native add-to-group menu, target identity, persistence, and running-only display")
        print("Verified context menu pin, stable app identity, new/existing group drops and transient cleanup")
    }
}

private final class OrganizationFixtureDrag: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingLocation: NSPoint
    let draggingPasteboard = NSPasteboard.withUniqueName()
    @MainActor init(window: NSWindow, point: NSPoint, tile: DockTile) throws {
        draggingDestinationWindow = window
        draggingLocation = point
        super.init()
        let payload = DockDrag(appID: tile.entry.apps.first!.id, entryID: tile.entry.id, groupID: tile.groupID)
        draggingPasteboard.declareTypes([DockDrag.pasteboardType], owner: nil)
        draggingPasteboard.setData(try JSONEncoder().encode(payload), forType: DockDrag.pasteboardType)
    }
    deinit { draggingPasteboard.releaseGlobally() }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
        classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

private extension DisplayCoordinator {
    /// Enter through the same workspace notifications as real processes. Only
    /// the source of running app identities is replaced with an isolated fixture.
    static func checkLifecycleNotifications(directory: URL, check: (Bool, String) -> Void) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = AppReference(id: "fixture.lifecycle.publisher", name: "Pinned", path: "/System/Applications/Notes.app")
        var config = DockConfiguration()
        config.showPreviews = false
        config.showBadges = false
        config.hideSystemDock = false
        config.entries = [DockEntry(name: app.name, apps: [app])]
        try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("configuration.json"))
        var running: [AppReference] = []
        let store = AppStore(directory: directory, runningAppsProvider: { running })
        let coordinator = DisplayCoordinator(store: store, presentsPanels: false)
        defer { coordinator.stop(); store.stopBackgroundServices() }
        // This fixture owns the visibility of an offscreen panel; a genuine
        // fullscreen Space elsewhere should have no influence on that choice.
        coordinator.visibility?.stop()
        coordinator.visibility = nil
        guard let dock = coordinator.docks.values.first, let tile = dock.strip.tiles.first else {
            fatalError("Missing pinned application in lifecycle notification fixture")
        }
        let minX = NSScreen.screens.map(\.frame.minX).min() ?? 0
        dock.panel.setFrameOrigin(NSPoint(x: minX - dock.panel.frame.width - 80, y: 0))
        dock.panel.ignoresMouseEvents = true
        dock.panel.orderFrontRegardless()
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        running = [app]
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.07))
        check(store.isRunning(app) && dock.strip.tiles.first === tile, "Workspace start rebuilt or lost the pinned tile")
        check(reduce ? tile.layer?.animation(forKey: "dock.runningState") == nil :
                tile.layer?.animation(forKey: "dock.runningState")?.duration == 0.46,
              "Workspace/Combine launch did not reach the existing pinned tile")
        running = []
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.07))
        check(!store.isRunning(app) && dock.strip.tiles.first === tile, "Workspace quit removed the persistent pin")
        check(reduce ? tile.layer?.animation(forKey: "dock.runningState") == nil :
                tile.layer?.animation(forKey: "dock.runningState")?.duration == 0.34,
              "Workspace/Combine exit did not replace the in-flight launch animation")
    }

    /// Exercise the production capture and playback on an offscreen row. The
    /// system application list, user preferences and physical pointer are untouched.
    func checkLifecycleMotion(_ check: (Bool, String) -> Void) {
        guard let saved = docks.first else { fatalError("lifecycle fixture needs one display") }
        // This isolated coordinator supplies fixture screens. Detach the real Space,
        // pointer and visibility observers before taking offscreen motion samples.
        stop()
        let panel = DockPanel()
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        let strip = DockStripView()
        let pinned = AppReference(id: "fixture.lifecycle.pinned", name: "Pinned", path: "/System/Applications/Notes.app")
        let active = AppReference(id: "fixture.lifecycle.transient", name: "Transient", path: "/System/Applications/Mail.app")
        let member = AppReference(id: "fixture.lifecycle.member", name: "Member", path: pinned.path)
        let kept = [DockEntry(name: pinned.name, apps: [pinned]), DockEntry(name: "Group", apps: [member], isGroup: true)]
        let all = kept + [DockEntry(name: active.name, apps: [active])]
        func populate(_ entries: [DockEntry]) {
            let size = strip.populate(entries: entries, store: store, maxWidth: 750) { _ in }
            let minX = NSScreen.screens.map(\.frame.minX).min() ?? 0
            panel.setFrame(NSRect(x: minX - size.width - 80, y: 0, width: size.width, height: size.height), display: false)
            strip.layoutSubtreeIfNeeded()
        }
        panel.contentView = strip
        populate(all)
        panel.orderFrontRegardless()
        docks = [saved.key: ScreenDock(screen: saved.value.screen, displayID: saved.value.displayID,
                                       panel: panel, strip: strip)]
        defer {
            panel.close()
            docks.removeAll()
        }
        let popup = DockPanel()
        popup.ignoresMouseEvents = true
        let memberStrip = DockStripView()
        let memberSize = memberStrip.populate(entries: [DockEntry(name: member.name, apps: [member])],
                                              groupID: kept[1].id, store: store, maxWidth: 200) { _ in }
        popup.contentView = memberStrip
        popup.setFrame(NSRect(origin: panel.frame.origin, size: memberSize), display: false)
        popup.orderFrontRegardless()
        groupPanel = popup
        defer { popup.close(); groupPanel = nil }
        renderedRunningIDs = [pinned.id, member.id, active.id]
        let ended = captureLifecycle(runningIDs: [], nextEntries: kept, structureChanged: true)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            check(ended == nil, "Reduce Motion scheduled application lifecycle animation")
            return
        }
        guard let ended else { check(false, "Missing quit transition"); return }
        check(ended.departures[saved.key]?.map(\.appID) == [active.id], "Pinned or grouped artwork was treated as a departed tile")
        populate(kept)
        finishLifecycle(ended)
        guard let ghost = panel.childWindows?.compactMap({ $0 as? DockDeparturePanel }).first else {
            check(false, "Transient quit did not leave fading artwork"); return
        }
        check(ghost.appID == active.id && ghost.ignoresMouseEvents, "Departing image captured input or displayed the wrong app")
        check(ghost.contentView?.layer?.animation(forKey: "dock.departure")?.duration == 0.34,
              "Departing icon did not receive the exit duration")
        check(strip.tiles.allSatisfy { $0.layer?.animation(forKey: "dock.runningState")?.duration == 0.34 },
              "Pinned/group quit did not keep their slots and show feedback")
        check(memberStrip.tiles[0].layer?.animation(forKey: "dock.runningState")?.duration == 0.34,
              "Expanded group member lacked quit feedback")
        CATransaction.flush()
        let firstOpacity = ghost.contentView?.layer?.presentation()?.opacity
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.13))
        let nextOpacity = ghost.contentView?.layer?.presentation()?.opacity
        check((firstOpacity ?? 0) > (nextOpacity ?? 1) + 0.08 && (nextOpacity ?? 0) > 0.02,
              "Transient artwork did not visibly fade between compositor frames")
        print("Exit opacity samples: \(firstOpacity ?? -1) → \(nextOpacity ?? -1)")
        guard let started = captureLifecycle(runningIDs: [pinned.id, active.id, member.id], nextEntries: all,
                                             structureChanged: true) else { check(false, "Missing launch transition"); return }
        populate(all)
        finishLifecycle(started)
        check(ghost.parent == nil && !ghost.isVisible, "Rapid relaunch left departing artwork on top of a live icon")
        let arrivals = strip.tiles.map { $0.layer?.animation(forKey: "dock.runningState") as? CAAnimationGroup }
        check(memberStrip.tiles[0].layer?.animation(forKey: "dock.runningState")?.duration == 0.46,
              "Expanded group member lacked launch feedback")
        check(arrivals.count == 3 && arrivals.allSatisfy { $0?.duration == 0.46 },
              "Launch lost motion for a pinned app, group member or transient app")
        check(arrivals[0]?.animations?.count == 1 && arrivals[1]?.animations?.count == 1 &&
              arrivals[2]?.animations?.count == 2, "Only newly inserted apps should fade in")
        check(captureLifecycle(runningIDs: [pinned.id, member.id, active.id], nextEntries: all,
                               structureChanged: true) == nil, "A repeated workspace refresh replayed the animation")
        guard let lastExit = captureLifecycle(runningIDs: [member.id, pinned.id], nextEntries: kept,
                                              structureChanged: true) else { check(false, "Missing final transient exit"); return }
        populate(kept)
        finishLifecycle(lastExit)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.65))
        check(panel.childWindows?.contains { $0 is DockDeparturePanel } != true, "Finished exit retained a child panel")
        populate([])
        renderedRunningIDs = []
        guard let firstLaunch = captureLifecycle(runningIDs: [active.id], nextEntries: [all[2]], structureChanged: true) else {
            check(false, "Empty strip lost first launch"); return
        }
        populate([all[2]])
        finishLifecycle(firstLaunch)
        let arrival = strip.tiles[0].layer?.animation(forKey: "dock.runningState") as? CAAnimationGroup
        check(arrival?.animations?.count == 2, "First app entering an empty row should fade in")
        CATransaction.flush()
        let early = strip.tiles[0].layer?.presentation()?.opacity
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.14))
        let mid = strip.tiles[0].layer?.presentation()?.opacity
        check((mid ?? 0) > (early ?? 1) + 0.06, "Arrival opacity did not increase between compositor frames")
        print("Arrival opacity samples: \(early ?? -1) → \(mid ?? -1)")
        guard let quitBeforeHide = captureLifecycle(runningIDs: [], nextEntries: [], structureChanged: true) else {
            check(false, "Missing exit before Dock hide"); return
        }
        populate([])
        finishLifecycle(quitBeforeHide)
        applyVisibility(.init(hidden: [saved.key], fullscreen: []))
        check(!panel.isVisible && panel.childWindows?.contains { $0 is DockDeparturePanel } != true,
              "Hiding the Dock left a departure image")
        print("Verified app launch, quit, persistent pins, groups, relaunch, empty row and hidden Dock cleanup")

    }
}
