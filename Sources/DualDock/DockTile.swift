import AppKit
import QuartzCore
import DualDockCore

extension DockIndicatorAppearance {
    var fillColor: NSColor {
        guard let color else { return .labelColor.withAlphaComponent(0.8) }
        return NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1)
    }
}

@MainActor
final class DockTile: NSView, NSDraggingSource {
    let entry: DockEntry
    let groupID: UUID?
    let store: AppStore
    var onPress: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    var onDrop: ((NSDraggingInfo, Bool, Bool) -> Bool)?
    var menuProvider: (() -> NSMenu?)?
    var prepareMenu: (() async -> NSMenu?)?
    var onContextMenuRequest: (() -> Void)?
    var menuPlacementBounds: ((NSScreen) -> NSRect)?
    private var menuTask: Task<Void, Never>?
    private var menuGeneration: UInt64 = 0
    /// Group rows stay horizontal, while their menus follow the parent Dock edge.
    var menuEdge: DockEdge?
    var onInteractionChanged: ((Bool) -> Void)?
    private var unitScale: CGFloat
    private var layoutEdge: DockEdge = .bottom
    private var indicatorTransform: DockAxisTransform?
    private var localIndicatorContent: CGRect?
    private var explicitIconBounds: NSRect?
    private var explicitDotBounds: NSRect?
    private var explicitContentBounds: NSRect?
    private var explicitHitBounds: NSRect?
    private var usesOpticalGeometry = false
    private var badgeRenderer = DockBadgeRenderer()
    private(set) var badgeScale: Double = 1
    // Independent backing planes let ordinary icons resize on the compositor
    // without repainting their bitmap and running indicator for each hover frame.
    private var artworkPlane: CALayer?
    private var indicatorPlane: CALayer?
    private var composited = false
    private var rasterPixels: CGFloat = 0
    private var hovered = false
    private var dragStart: NSPoint?
    private var dragging = false
    private var suppressMouseUp = false
    private var ownsInteraction = false
    private var destinationInteraction = false
    private var dwell: DispatchWorkItem?
    private(set) var mergeReady = false
    private var dragInside = false {
        didSet { if dragInside != oldValue { refreshCompositedArtwork() } }
    }
    private var dropAfter = false
    private var centralDrop = false
    private var backingScale: CGFloat = 0
    private var backingColorSpace: NSColorSpace?

    init(entry: DockEntry, groupID: UUID?, store: AppStore, size: CGFloat) {
        self.entry = entry
        self.groupID = groupID
        self.store = store
        unitScale = size / 48
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size + 16 * unitScale))
        wantsLayer = true
        // Geometry changes alone must not recache unchanged pixels. The local
        // icon/dot checks below explicitly invalidate all appearance changes.
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layerContentsPlacement = .scaleAxesIndependently
        toolTip = entry.name
        registerForDraggedTypes([DockDrag.pasteboardType, .fileURL])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        refreshBadge()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelPendingMenu() }
    }

    func cancelPendingMenu() {
        guard menuTask != nil else { return }
        menuGeneration &+= 1
        menuTask?.cancel()
        menuTask = nil
        endInteraction()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rasterPixels = 0
        refreshCompositedArtwork()
        needsDisplay = true
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 1
        let colorSpace = window?.colorSpace
        guard backingScale != scale || backingColorSpace != colorSpace else { return }
        backingScale = scale
        backingColorSpace = colorSpace
        rasterPixels = 0
        refreshCompositedArtwork()
        needsDisplay = true
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { onPress?(); return true }
    override func accessibilityPerformShowMenu() -> Bool {
        guard menuProvider != nil else { return false }
        DispatchQueue.main.async { [weak self] in self?.showContextMenu() }
        return true
    }

    var visualIconBounds: NSRect {
        if let explicitIconBounds { return explicitIconBounds }
        let side = max(1, bounds.height - 16 * unitScale)
        return NSRect(x: (bounds.width - side) / 2, y: 8 * unitScale, width: side, height: side)
    }

    /// All rectangles arrive in the document coordinate space. Only positions
    /// transform between edges; the image, folder and badge remain upright.
    func applyGeometry(frame: NSRect, iconFrame: NSRect, dotFrame: NSRect,
                       baseIconSize: CGFloat, edge: DockEdge, contentFrame: NSRect? = nil, hitFrame: NSRect? = nil,
                       optical: Bool = false, indicatorTransform: DockAxisTransform? = nil, indicatorContent: CGRect? = nil) {
        let icon = iconFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let dot = dotFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let content = (contentFrame ?? iconFrame).offsetBy(dx: -frame.minX, dy: -frame.minY)
        let indicatorBody = (indicatorContent ?? contentFrame ?? iconFrame).offsetBy(dx: -frame.minX, dy: -frame.minY)
        let hit = (hitFrame ?? frame).offsetBy(dx: -frame.minX, dy: -frame.minY)
        let scale = (baseIconSize.isFinite ? max(1, baseIconSize) : 48) / 48
        // A translated layer keeps the same pixels. Only local drawing geometry
        // invalidates its backing image; subtracting large document coordinates
        // can introduce insignificant floating-point noise in those local rects.
        func same(_ lhs: NSRect?, _ rhs: NSRect) -> Bool {
            guard let lhs else { return false }
            return abs(lhs.minX - rhs.minX) < 0.000001 && abs(lhs.minY - rhs.minY) < 0.000001
                && abs(lhs.width - rhs.width) < 0.000001 && abs(lhs.height - rhs.height) < 0.000001
        }
        let sizeChanged = abs(self.frame.width - frame.width) >= 0.000001
            || abs(self.frame.height - frame.height) >= 0.000001
        let changed = sizeChanged || self.indicatorTransform != indicatorTransform || !same(localIndicatorContent, indicatorBody)
            || !same(explicitIconBounds, icon) || !same(explicitDotBounds, dot)
            || !same(explicitContentBounds, content) || unitScale != scale || layoutEdge != edge
            || usesOpticalGeometry != optical
            || (!same(explicitHitBounds, hit) && store.badgeLabel(for: entry) != nil)
        if self.frame.origin != frame.origin { setFrameOrigin(frame.origin) }
        if sizeChanged { setFrameSize(frame.size) }
        explicitIconBounds = icon
        explicitDotBounds = dot
        explicitContentBounds = content
        explicitHitBounds = hit
        usesOpticalGeometry = optical
        unitScale = scale
        layoutEdge = edge
        self.indicatorTransform = indicatorTransform
        localIndicatorContent = indicatorBody
        if changed {
            if composited { updateCompositedGeometry() }
            else { needsDisplay = true }
        }
    }

    var visibleContentBounds: NSRect { explicitContentBounds ?? visualIconBounds }
    var interactionBounds: NSRect { explicitHitBounds ?? bounds }

    var paintedGroupBounds: NSRect {
        let folder = DockFolderArtwork.body(in: visualIconBounds, style: store.configuration.folderAppearance.style)
        guard let label = store.badgeLabel(for: entry),
              let badge = badgeRenderer.frame(label, in: visibleContentBounds, tileBounds: bounds,
                                              hitBounds: interactionBounds, scale: CGFloat(badgeScale)) else { return folder }
        return folder.union(badge)
    }

    var runningIndicatorBounds: NSRect {
        let standard = explicitDotBounds ?? NSRect(x: bounds.midX - 2 * unitScale, y: 2 * unitScale,
                                                   width: 4 * unitScale, height: 4 * unitScale)
        let appearance = store.configuration.runningIndicator
        if appearance.usesSystemGeometry(hovered: hovered) { return standard }
        let transform = indicatorTransform ?? DockAxisTransform(edge: layoutEdge,
            length: layoutEdge.isHorizontal ? frame.maxX : frame.maxY,
            thickness: layoutEdge.isHorizontal ? frame.maxY : frame.maxX)
        func inDocument(_ rect: CGRect) -> CGRect {
            rect.offsetBy(dx: frame.minX, dy: frame.minY)
        }
        let canonical = appearance.canonicalFrame(content: transform.rectToCanonical(inDocument(localIndicatorContent ?? visibleContentBounds)),
            tile: transform.rectToCanonical(frame), defaultFrame: transform.rectToCanonical(inDocument(standard)),
            hovered: hovered, backingScale: window?.backingScaleFactor ?? 2)
        return transform.rectToPhysical(canonical).offsetBy(dx: -frame.minX, dy: -frame.minY)
    }

    /// Pinning replaces the transient running entry's UUID with its saved UUID.
    /// The app identity still describes the same artwork on both sides of the divider.
    var organizationMotionID: String {
        if !entry.isGroup, let app = entry.apps.first { return "app:" + app.id }
        return "group:" + entry.id.uuidString
    }

    var presentedIconCenterOnScreen: CGPoint? {
        guard let window, let parent = superview, visibleRect.intersects(visualIconBounds) else { return nil }
        var point = parent.convert(NSPoint(x: visualIconBounds.midX, y: visualIconBounds.midY), from: self)
        if let layer, layer.animation(forKey: "dock.reflow") != nil, let moving = layer.presentation() {
            point.x += moving.position.x - layer.position.x
            point.y += moving.position.y - layer.position.y
        }
        return window.convertPoint(toScreen: parent.convert(point, to: nil))
    }

    /// Only the backing pixels travel. Hover geometry, manual scrolling and
    /// accessibility targets already describe the new settled arrangement.
    func animateReflow(from previousCenterOnScreen: CGPoint, emphasizesPin: Bool = false,
                       duration: CFTimeInterval = 0.42) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let window, let layer, let parent = superview, visibleRect.intersects(visualIconBounds) else { return }
        let old = parent.convert(window.convertPoint(fromScreen: previousCenterOnScreen), from: nil)
        let destination = parent.convert(NSPoint(x: visualIconBounds.midX, y: visualIconBounds.midY), from: self)
        let delta = CGPoint(x: old.x - destination.x, y: old.y - destination.y)
        guard emphasizesPin || hypot(delta.x, delta.y) > 0.75 else { return }

        let translation = CAKeyframeAnimation(keyPath: "position")
        translation.isAdditive = true
        let ease = CAMediaTimingFunction(name: .easeOut)
        if emphasizesPin {
            // There may only be a divider between the old and new slot, or no
            // movement at all in Running Only. A small inward lift marks the pin.
            let lift = min(12, max(4, visualIconBounds.width * 0.16))
            var midpoint = CGPoint(x: delta.x * 0.42, y: delta.y * 0.42)
            switch layoutEdge {
            case .bottom: midpoint.y += lift
            case .top: midpoint.y -= lift
            case .left: midpoint.x += lift
            case .right: midpoint.x -= lift
            }
            translation.values = [NSValue(point: delta), NSValue(point: midpoint), NSValue(point: .zero)]
            translation.keyTimes = [0, 0.42, 1]
            translation.timingFunctions = [ease, CAMediaTimingFunction(name: .easeInEaseOut)]
        } else {
            translation.values = [NSValue(point: delta), NSValue(point: .zero)]
            translation.timingFunctions = [ease]
        }
        translation.duration = duration
        layer.add(translation, forKey: "dock.reflow")
        if emphasizesPin {
            let foremost = CABasicAnimation(keyPath: "zPosition")
            foremost.fromValue = 4
            foremost.toValue = 4
            foremost.duration = duration
            layer.add(foremost, forKey: "dock.pinForeground")
        }
    }

    /// Continue the released drag image briefly at its destination. Keep it on
    /// the target's layer so replacing/removing a folder also removes its feedback.
    func animateDropIntoFolder(_ app: AppReference, from releasePoint: CGPoint) {
        guard entry.isGroup, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let window, let layer, visibleRect.intersects(visualIconBounds) else { return }
        let icon = visualIconBounds
        let center = CGPoint(x: icon.midX, y: icon.midY)
        let release = convert(window.convertPoint(fromScreen: releasePoint), from: nil)
        // Dropping into the open member panel can originate outside the main Dock.
        // Keep the visible final portion of the trajectory inside the folder tile.
        let span = icon.width * 0.48
        let start = CGPoint(x: center.x + max(-span, min(span, release.x - center.x)),
                            y: center.y + max(-span, min(span, release.y - center.y)))
        let style = store.configuration.folderAppearance.style
        let index = entry.apps.firstIndex { $0.id == app.id }
        let target = DockFolderArtwork.memberFrame(index: index, count: entry.apps.count, in: icon, style: style)
        let ghost = CALayer()
        ghost.name = "dock.folderIncoming"
        ghost.bounds = CGRect(origin: .zero, size: icon.size)
        ghost.position = CGPoint(x: target.midX, y: target.midY)
        ghost.contents = store.icon(for: app).cgImage(forProposedRect: nil, context: nil, hints: nil)
        ghost.opacity = 0
        layer.sublayers?.filter { $0.name == ghost.name }.forEach { $0.removeFromSuperlayer() }

        let travel = CABasicAnimation(keyPath: "position")
        travel.fromValue = NSValue(point: start)
        travel.toValue = NSValue(point: ghost.position)
        let shrink = CABasicAnimation(keyPath: "transform.scale")
        shrink.fromValue = 0.95
        shrink.toValue = target.width / max(1, icon.width)
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0]
        fade.keyTimes = [0, 0.72, 1]
        let arrival = CAAnimationGroup()
        arrival.animations = [travel, shrink, fade]
        arrival.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        arrival.duration = 0.46
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak ghost] in ghost?.removeFromSuperlayer() }
        layer.addSublayer(ghost)
        ghost.add(arrival, forKey: "dock.folderDrop")
        CATransaction.commit()
    }

    func setHovered(_ value: Bool) {
        guard hovered != value else { return }
        hovered = value
        let appearance = store.configuration.runningIndicator
        if appearance.normalSize != appearance.hoverSize { refreshRunningIndicator() }
        onHover?(value)
    }

    func refreshRunningIndicator() {
        if composited {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                indicatorPlane?.backgroundColor = store.configuration.runningIndicator.fillColor.cgColor
            }
            updateIndicatorGeometry()
        } else {
            needsDisplay = true
        }
    }

    func refreshBadgeScale() {
        let newScale = store.configuration.badgeScale
        guard newScale != badgeScale, store.badgeLabel(for: entry) != nil else { return }
        badgeScale = newScale
        needsDisplay = true
    }

    func refreshBadge() {
        badgeScale = store.configuration.badgeScale
        refreshCompositedArtwork()
        needsDisplay = true
        let base = entry.isGroup ? L("应用组 \(entry.name)，\(entry.apps.count) 个应用", "App group \(entry.name), \(entry.apps.count) apps") : entry.name
        if let badge = store.badgeLabel(for: entry) {
            setAccessibilityLabel(entry.isGroup ? L("\(base)，有未读提醒", "\(base), unread notifications") : L("\(base)，消息角标 \(badge)", "\(base), badge \(badge)"))
        } else {
            setAccessibilityLabel(base)
        }
    }

    private func refreshCompositedArtwork() {
        guard let parent = layer else { return }
        var enabled = !entry.isGroup && !dragInside && store.badgeLabel(for: entry) == nil && entry.apps.first != nil
        if enabled, artworkPlane == nil {
            let icon = CALayer()
            let dot = CALayer()
            icon.name = "dock.icon"
            dot.name = "dock.indicator"
            let noActions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(),
                             "hidden": NSNull(), "cornerRadius": NSNull(), "backgroundColor": NSNull()]
            icon.actions = noActions
            dot.actions = noActions
            icon.minificationFilter = .trilinear
            parent.addSublayer(icon)
            parent.addSublayer(dot)
            artworkPlane = icon
            indicatorPlane = dot
        }
        if enabled { enabled = prepareRaster() }
        if composited != enabled {
            composited = enabled
            artworkPlane?.isHidden = !enabled
            indicatorPlane?.isHidden = !enabled
            needsDisplay = true
        }
        guard enabled, let app = entry.apps.first else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            indicatorPlane?.backgroundColor = store.configuration.runningIndicator.fillColor.cgColor
        }
        indicatorPlane?.isHidden = !store.isRunning(app)
        updateCompositedGeometry()
    }

    /// Reuse the current native icon representation until a bigger backing
    /// bitmap is needed. Zooming or resizing back down does not decode it again.
    private func prepareRaster() -> Bool {
        guard let plane = artworkPlane, let app = entry.apps.first else { return false }
        let scale = max(1, window?.backingScaleFactor ?? 2)
        let points = max(visualIconBounds.width, unitScale * 48 * 1.5)
        guard rasterPixels < points * scale else { return plane.contents != nil }
        var proposed = NSRect(x: 0, y: 0, width: points, height: points)
        guard let bitmap = store.icon(for: app).cgImage(forProposedRect: &proposed, context: nil, hints: nil)
        else { return plane.contents != nil }
        plane.contents = bitmap
        plane.contentsScale = scale
        rasterPixels = max(points * scale, CGFloat(bitmap.width))
        return true
    }

    private func updateCompositedGeometry() {
        _ = prepareRaster()
        if artworkPlane?.frame != visualIconBounds { artworkPlane?.frame = visualIconBounds }
        updateIndicatorGeometry()
    }

    private func updateIndicatorGeometry() {
        let dot = runningIndicatorBounds
        if indicatorPlane?.frame != dot { indicatorPlane?.frame = dot }
        let radius = store.configuration.runningIndicator.cornerRadius(in: dot)
        if indicatorPlane?.cornerRadius != radius { indicatorPlane?.cornerRadius = radius }
    }

    override func draw(_ dirtyRect: NSRect) {
        if !composited { drawSnapshot() }
    }

    /// A drag image / explicit bitmap capture includes the compositor planes.
    func drawSnapshot() {
        NSGraphicsContext.current?.imageInterpolation = .high
        let iconRect = visualIconBounds
        if mergeReady {
            NSColor.controlAccentColor.withAlphaComponent(0.28).setFill()
            NSBezierPath(roundedRect: iconRect.insetBy(dx: -2 * unitScale, dy: -2 * unitScale), xRadius: 12 * unitScale, yRadius: 12 * unitScale).fill()
        }
        if entry.isGroup {
            let appearance = store.configuration.folderAppearance
            let icons = entry.apps.prefix(DockFolderArtwork.visibleMemberCount(for: appearance.style))
                .map { store.icon(for: $0) }
            DockFolderArtwork.draw(in: iconRect, appearance: appearance, icons: icons)
        }
        else if let app = entry.apps.first { store.icon(for: app).draw(in: iconRect) }
        if entry.apps.contains(where: store.isRunning) {
            let style = store.configuration.runningIndicator
            let dot = runningIndicatorBounds
            style.fillColor.setFill()
            let radius = style.cornerRadius(in: dot)
            NSBezierPath(roundedRect: dot, xRadius: radius, yRadius: radius).fill()
        }
        if dragInside && !mergeReady {
            NSColor.controlAccentColor.setFill()
            let width = max(1, 2 * unitScale)
            let marker: NSRect
            if layoutEdge.isHorizontal {
                marker = NSRect(x: dropAfter ? bounds.maxX - width : bounds.minX,
                                y: bounds.minY + 6 * unitScale, width: width,
                                height: max(1, bounds.height - 12 * unitScale))
            } else {
                marker = NSRect(x: bounds.minX + 6 * unitScale,
                                y: dropAfter ? bounds.minY : bounds.maxY - width,
                                width: max(1, bounds.width - 12 * unitScale), height: width)
            }
            NSBezierPath(roundedRect: marker, xRadius: width / 2, yRadius: width / 2).fill()
        }
        if let label = store.badgeLabel(for: entry) {
            badgeRenderer.draw(label, in: visibleContentBounds, tileBounds: bounds,
                               hitBounds: interactionBounds, scale: CGFloat(badgeScale))
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            suppressMouseUp = true
            showContextMenu()
            return
        }
        suppressMouseUp = false
        beginInteraction()
        dragStart = convert(event.locationInWindow, from: nil)
        dragging = false
    }

    override func mouseUp(with event: NSEvent) {
        if suppressMouseUp { suppressMouseUp = false; return }
        let shouldOpen = !dragging && interactionBounds.contains(convert(event.locationInWindow, from: nil))
        dragStart = nil
        endInteraction()
        if shouldOpen { onPress?() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !dragging, let start = dragStart else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - start.x, point.y - start.y) > 5 else { return }
        dragging = true
        suppressMouseUp = true
        onHover?(false)
        let payload = DockDrag(appID: entry.isGroup ? nil : entry.apps.first?.id, entryID: entry.id, groupID: groupID)
        let item = NSPasteboardItem()
        guard let data = try? JSONEncoder().encode(payload) else { dragging = false; endInteraction(); return }
        item.setData(data, forType: DockDrag.pasteboardType)
        let drag = NSDraggingItem(pasteboardWriter: item)
        let image = NSImage(size: bounds.size)
        image.lockFocus(); drawSnapshot(); image.unlockFocus()
        drag.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [drag], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { context == .withinApplication ? .move : [] }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragging = false
        dragStart = nil
        endInteraction()
    }

    override func rightMouseDown(with event: NSEvent) { showContextMenu() }

    private func showContextMenu() {
        guard let window else { return }
        onContextMenuRequest?()
        cancelPendingMenu()
        beginInteraction()
        onHover?(false)
        if let prepareMenu {
            menuGeneration &+= 1
            let generation = menuGeneration
            menuTask = Task { [weak self, weak window] in
                let menu = await prepareMenu()
                guard let self, self.menuGeneration == generation else { return }
                defer {
                    if self.menuGeneration == generation { self.menuTask = nil; self.endInteraction() }
                }
                guard !Task.isCancelled, let window, self.window === window,
                      window.isVisible, let menu else { return }
                self.presentContextMenu(menu, window: window)
            }
        } else {
            defer { endInteraction() }
            guard let menu = menuProvider?() else { return }
            presentContextMenu(menu, window: window)
        }
    }

    private func presentContextMenu(_ menu: NSMenu, window: NSWindow) {
        let icon = window.convertToScreen(convert(visibleContentBounds, to: nil))
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: icon.midX, y: icon.midY)) } ?? window.screen
        guard let screen else { return }
        menu.update()
        let origin = DockMenuPlacement.origin(icon: icon, menuSize: menu.size, visibleScreen: menuPlacementBounds?(screen) ?? screen.visibleFrame,
                                              edge: menuEdge ?? layoutEdge)
        menu.popUp(positioning: nil, at: origin, in: nil)
    }

    private func beginInteraction() {
        guard !ownsInteraction else { return }
        ownsInteraction = true
        onInteractionChanged?(true)
    }
    private func endInteraction() {
        guard ownsInteraction else { return }
        ownsInteraction = false
        onInteractionChanged?(false)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dragInside = true
        if !destinationInteraction { destinationInteraction = true; onInteractionChanged?(true) }
        updateDropPosition(sender)
        return DockDrag.read(sender) == nil ? .copy : .move
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { updateDropPosition(sender); return DockDrag.read(sender) == nil ? .copy : .move }

    private func updateDropPosition(_ sender: NSDraggingInfo) {
        let point = convert(sender.draggingLocation, from: nil)
        let position = dropPosition(at: point)
        dropAfter = position.after
        let central = position.central
        let payload = DockDrag.read(sender)
        let canMerge = groupID == nil && central && (payload?.appID != nil || payload == nil)
            && payload?.appID != entry.apps.first?.id
        if canMerge && !centralDrop {
            let work = DispatchWorkItem { [weak self] in self?.mergeReady = true; self?.needsDisplay = true }
            dwell = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (entry.isGroup ? 0.15 : 0.6), execute: work)
        } else if !canMerge { dwell?.cancel(); dwell = nil; mergeReady = false }
        centralDrop = canMerge
        needsDisplay = true
    }

    /// Express order along the visible row: left-to-right or top-to-bottom.
    func dropPosition(at point: NSPoint) -> (after: Bool, central: Bool) {
        let region = usesOpticalGeometry ? visibleContentBounds : bounds
        let fraction = layoutEdge.isHorizontal
            ? (point.x - region.minX) / max(1, region.width)
            : (region.maxY - point.y) / max(1, region.height)
        return (fraction > 0.5, fraction > 0.22 && fraction < 0.78
                && (!usesOpticalGeometry || region.contains(point)))
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { clearDrop() }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let result = onDrop?(sender, mergeReady, dropAfter) ?? false
        clearDrop()
        return result
    }
    private func clearDrop() {
        dwell?.cancel(); dwell = nil; mergeReady = false; dragInside = false; centralDrop = false
        if destinationInteraction { destinationInteraction = false; onInteractionChanged?(false) }
        needsDisplay = true
    }
}

/// A tile retains its most recently measured badge so changes to the user's
/// scale can reuse the same typography while the slider tracks the pointer.
@MainActor
struct DockBadgeRenderer {
    private struct TextLayout {
        let label: String
        let iconWidth: CGFloat
        let widthLimit: CGFloat
        let size: NSSize
        let attributedText: NSAttributedString
        let textRect: NSRect
    }

    private var lastLayout: TextLayout?

    mutating func frame(_ label: String, in icon: NSRect, tileBounds: NSRect,
                        hitBounds: NSRect, scale: CGFloat) -> NSRect? {
        measurement(label, in: icon, tileBounds: tileBounds, hitBounds: hitBounds, scale: scale)?.frame
    }

    private mutating func measurement(_ label: String, in icon: NSRect, tileBounds: NSRect,
                                      hitBounds: NSRect, scale: CGFloat) -> (frame: NSRect, text: TextLayout?)? {
        // Optical spacing can overlap transparent image canvases. Restrict
        // the badge to this tile's ownership even on a vertical, gapless Dock.
        let area = tileBounds.intersection(hitBounds)
        let visible = icon.intersection(area)
        guard !visible.isEmpty, !visible.isNull else { return nil }
        let range = DockConfiguration.badgeScaleRange
        let factor = scale.isFinite ? min(CGFloat(range.upperBound), max(CGFloat(range.lowerBound), scale)) : 1
        if min(icon.width, icon.height) < 18 {
            let side = min(visible.width, visible.height)
            let diameter = min(side, min(6, max(2, side * 0.35)) * factor)
            return (NSRect(x: visible.maxX - diameter, y: visible.maxY - diameter,
                           width: diameter, height: diameter), nil)
        }

        let right = min(visible.maxX, tileBounds.maxX - 1)
        let top = min(area.maxY, tileBounds.maxY - 1, icon.maxY + 2 * icon.width / 48)
        let availableWidth = right - visible.minX
        let availableHeight = top - visible.minY
        guard availableWidth > 0, availableHeight > 0 else { return nil }

        let layout = textLayout(label, iconWidth: icon.width,
                                widthLimit: max(12, min(tileBounds.width - 2, icon.width * 0.88)))
        let fitted = min(factor, availableWidth / layout.size.width, availableHeight / layout.size.height)
        return (NSRect(x: right - layout.size.width * fitted, y: top - layout.size.height * fitted,
                       width: layout.size.width * fitted, height: layout.size.height * fitted), layout)
    }

    mutating func draw(_ label: String, in icon: NSRect, tileBounds: NSRect,
                       hitBounds: NSRect, scale: CGFloat) {
        guard let context = NSGraphicsContext.current?.cgContext,
              let (badge, layout) = measurement(label, in: icon, tileBounds: tileBounds, hitBounds: hitBounds, scale: scale) else { return }
        NSColor.systemRed.setFill()
        guard let layout else {
            NSBezierPath(ovalIn: badge).fill()
            return
        }
        let fitted = badge.height / layout.size.height
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: badge.minX, y: badge.minY)
        context.scaleBy(x: fitted, y: fitted)
        let rect = NSRect(origin: .zero, size: layout.size)
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        layout.attributedText.draw(in: layout.textRect)
    }

    private mutating func textLayout(_ label: String, iconWidth: CGFloat, widthLimit: CGFloat) -> TextLayout {
        if let layout = lastLayout, layout.label == label,
           layout.iconWidth == iconWidth, layout.widthLimit == widthLimit { return layout }

        let unit = iconWidth / 48
        let text = label as NSString
        var pointSize = max(7, iconWidth * 0.22)
        var font = NSFont.systemFont(ofSize: pointSize, weight: .semibold)
        var textSize = text.size(withAttributes: [.font: font])
        while textSize.width + 6 * unit > widthLimit && pointSize > 5 {
            pointSize -= 0.5
            font = NSFont.systemFont(ofSize: pointSize, weight: .semibold)
            textSize = text.size(withAttributes: [.font: font])
        }
        let height = max(12, textSize.height + 2 * unit)
        let width = label.count == 1 ? height : min(widthLimit, max(height, textSize.width + 7 * unit))
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let attributed = NSAttributedString(string: label, attributes: [
            .font: font, .foregroundColor: NSColor.white, .paragraphStyle: style
        ])
        let layout = TextLayout(label: label, iconWidth: iconWidth, widthLimit: widthLimit,
            size: NSSize(width: width, height: height), attributedText: attributed,
            textRect: NSRect(x: 1, y: (height - textSize.height) / 2,
                             width: width - 2, height: textSize.height))
        lastLayout = layout
        return layout
    }
}
