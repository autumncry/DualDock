import AppKit
import QuartzCore
import DualDockCore

struct DockDrag: Codable {
    static let pasteboardType = NSPasteboard.PasteboardType((Bundle.main.bundleIdentifier ?? "local.ronny.DualDock") + ".item")
    var appID: String?
    var entryID: UUID
    var groupID: UUID?

    static func read(_ info: NSDraggingInfo) -> DockDrag? {
        guard let data = info.draggingPasteboard.data(forType: pasteboardType) else { return nil }
        return try? JSONDecoder().decode(DockDrag.self, from: data)
    }
}

@MainActor
final class DockPanel: NSPanel {
    private static let normalBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private var dispatchingContextClick = false
    private weak var trackedContextMenu: NSMenu?
    var holdsContextMenu: Bool { dispatchingContextClick || trackedContextMenu != nil }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .init(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        // Fullscreen overlay membership is enabled only after edge reveal,
        // keeping the normal desktop panel out of fullscreen entry animations.
        collectionBehavior = Self.normalBehavior
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(menuBegan(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuEnded(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
    }

    @objc private func menuBegan(_ note: Notification) {
        guard dispatchingContextClick, trackedContextMenu == nil else { return }
        trackedContextMenu = note.object as? NSMenu
    }

    @objc private func menuEnded(_ note: Notification) {
        if let menu = note.object as? NSMenu, menu === trackedContextMenu { trackedContextMenu = nil }
    }

    /// AppKit owns contextual menu dispatch, including menus built by a SwiftUI card.
    /// Keep this panel engaged until the menu it opened ends tracking.
    func dispatchContextClick(_ dispatch: () -> Void) {
        let previous = dispatchingContextClick
        dispatchingContextClick = true
        defer { dispatchingContextClick = previous }
        dispatch()
    }

    override func sendEvent(_ event: NSEvent) {
        // Handle contact before either the app row or the SwiftUI tools' native
        // scroll view consumes it. Nothing is intercepted outside this panel.
        if event.type == .scrollWheel, let strip = contentView as? DockStripView,
           strip.routeShelfScroll(event) { return }
        if contentView is DockStripView,
           event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            dispatchContextClick { super.sendEvent(event) }
            return
        }
        super.sendEvent(event)
    }

    func setFullscreenOverlay(_ enabled: Bool) {
        let behavior = enabled
            ? Self.normalBehavior.union([.canJoinAllApplications, .fullScreenAuxiliary])
            : Self.normalBehavior
        if collectionBehavior != behavior { collectionBehavior = behavior }
    }

    /// NSWindow rounds its frame to whole points. Keep the fractional remainder
    /// in the content placement so a continuously resized bar stays centered in
    /// screen coordinates instead of walking back and forth by almost 1 point.
    func placeDock(_ strip: DockStripView, in bounds: NSRect, display: Bool) {
        guard let geometry = strip.layoutGeometry else { return }
        let desired = geometry.panelFrame(in: bounds)
        // Enclose both endpoints before AppKit rounds. Rounding origin and size
        // separately can otherwise clip a fractional strip at the far edge.
        let enclosing = desired.integral
        let frameChanged = frame != enclosing
        if frameChanged { setFrame(enclosing, display: false) }
        let origin = NSPoint(x: desired.minX - frame.minX, y: desired.minY - frame.minY)
        if strip.frame.origin != origin {
            strip.setFrameOrigin(origin)
            strip.needsLayout = true
        }
        if frameChanged { strip.needsLayout = true }
        strip.layoutSubtreeIfNeeded()
        if display { displayIfNeeded() }
    }
}

@MainActor
final class DockDocumentView: NSView {
    var onDropAtEnd: ((NSDraggingInfo) -> Bool)?
    var onInteractionChanged: ((Bool) -> Void)?
    var tileHitTest: ((NSPoint) -> NSView?)?
    private var dragActive = false
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([DockDrag.pasteboardType, .fileURL])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return tileHitTest?(local) ?? (bounds.contains(local) ? self : nil)
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if !dragActive { dragActive = true; onInteractionChanged?(true) }
        return DockDrag.read(sender) == nil ? .copy : .move
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { DockDrag.read(sender) == nil ? .copy : .move }
    override func draggingExited(_ sender: NSDraggingInfo?) { endDrag() }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let result = onDropAtEnd?(sender) ?? false
        endDrag()
        return result
    }
    private func endDrag() {
        if dragActive { dragActive = false; onInteractionChanged?(false) }
    }
}

@MainActor
private final class DockScrollView: NSScrollView {
    var onUserScroll: (() -> Void)?
    var allowsHorizontalScrolling = false
    private var handlingWheel = false
    override func scrollWheel(with event: NSEvent) {
        // A non-scrollable row must not move by a fractional backing pixel.
        // An unhandled edge event can also return here through the responder
        // chain (the strip forwards wheel input to this view); handle it once.
        guard allowsHorizontalScrolling, !handlingWheel else { return }
        handlingWheel = true
        defer { handlingWheel = false }
        let previous = contentView.bounds.origin
        super.scrollWheel(with: event)
        if contentView.bounds.origin != previous { onUserScroll?() }
    }
}

@MainActor
private final class DockAnimationTarget: NSObject {
    weak var owner: DockStripView?
    init(_ owner: DockStripView) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) { owner?.animationTick(link) }
}

@MainActor
final class DockStripView: NSView {
    private var artworkBounds: [CGRect] = []
    private let backdrop = NSVisualEffectView()
    var backdropFrame: NSRect { backdrop.frame }
    private let pageCanvas = NSView()
    private let scrolling = DockScrollView()
    private var toolsSurface: DockShelfSurface?
    private(set) var page: DockShelfPage = .apps
    private var gesture = DockShelfGesture()
    private var pagingProgress: CGFloat?
    private weak var pageSettings: AppStore?
    private var pageSettlement: (from: CGFloat, startTime: CFTimeInterval, duration: CFTimeInterval)?
    private var transitionID: UInt = 0
    private var scrubbing = false
    var canStartPaging: (() -> Bool)?
    var onPageMotionBegan: (() -> Void)?
    var onPageChanged: ((DockShelfPage) -> Void)?
    var scroll: NSScrollView { scrolling }
    let document = DockDocumentView(frame: .zero)
    private(set) var tiles: [DockTile] = []
    var settingsAction: (() -> Void)?
    var pointerIsOccluded: ((NSPoint) -> Bool)?
    var holdsMagnification = false {
        didSet {
            guard holdsMagnification != oldValue else { return }
            if holdsMagnification {
                displayLink?.isPaused = true
                animationTiming.pause()
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.holdsMagnification else { return }
                    self.updatePointer(force: true)
                }
            }
        }
    }
    var resizeInteractionAllowed: (() -> Bool)?
    var onResizeBegan: (() -> Void)?
    var onResizeChanged: ((DockManualSizing) -> Void)?
    var onResizeEnded: ((DockManualSizing?) -> Void)?
    private(set) var desiredWidth: CGFloat = 200
    var layoutGeometry: DockGeometry? { currentGeometry }
    var isResizing: Bool { resizeSession?.started == true }
    var isInteracting: Bool {
        interactionDepth > 0 || resizeSession != nil || scrubbing || pagingProgress != nil
            || (window as? DockPanel)?.holdsContextMenu == true
    }
    private var scrollOriginRemainder = NSPoint.zero
    private var layoutScrollOffset: CGFloat?
    var scrollOffset: CGFloat {
        let logicalBounds = scrolling.contentView.bounds.offsetBy(dx: scrollOriginRemainder.x,
                                                                  dy: scrollOriginRemainder.y)
        return currentGeometry?.canonicalScrollOffset(clipBounds: logicalBounds,
                                               actualDocumentSize: document.frame.size) ?? 0
    }

    private struct ResizeSession {
        let point: NSPoint
        let handle: DockResizeHandle
        let edge: DockEdge
        let sizing: DockManualSizing
        let bounds: DockResizeBounds
        let clickTile: DockTile?
        var started = false
        var proposed: DockManualSizing
    }
    private var resizeSession: ResizeSession?
    private(set) var presentation: DockPresentation?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var divider: NSBox?
    private var emptyLabel: NSTextField?
    private var tracking: NSTrackingArea?
    private var isGroup = false
    private var dividerIndex: Int?
    private var baseGeometry: DockGeometry?
    private var currentGeometry: DockGeometry?
    private var targetGeometry: DockGeometry?
    private var targetNeedsUpdate = false
    private var targetScrollOffset: CGFloat = 0
    private var focusIndex: CGFloat?
    private var terminalIndex: Int?
    private var terminalDisplacement: CGFloat = 0
    private var terminalAnchor: CGFloat?
    private var hoveredIndex: Int?
    private var interactionDepth = 0
    private var waitingForMouseRelease = false
    private var lastMousePoint: NSPoint?
    private var displayLink: CADisplayLink?
    private var animationTarget: DockAnimationTarget?
    private var animationTiming = DockAnimationTiming()
    private struct CursorLayout: Equatable {
        let frame: NSRect
        let edge: DockEdge
        let enabled: Bool
    }
    private var cursorLayout: CursorLayout?
    private var ownsResizeCursor = false
    private struct ContainerLayout: Equatable {
        let canvasSize: CGSize
        let documentSize: CGSize
        let viewport: CGRect
        let backdrop: CGRect
        let thickness: CGFloat
    }
    private var containerLayout: ContainerLayout?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        registerForDraggedTypes([DockDrag.pasteboardType, .fileURL])
        backdrop.material = .hudWindow
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.masksToBounds = true
        backdrop.layer?.borderWidth = 0.5
        backdrop.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        addSubview(backdrop)
        scrolling.drawsBackground = false
        scrolling.hasHorizontalScroller = false
        scrolling.hasVerticalScroller = false
        scrolling.scrollerStyle = .overlay
        scrolling.horizontalScrollElasticity = .none
        scrolling.verticalScrollElasticity = .none
        scrolling.documentView = document
        scrolling.onUserScroll = { [weak self] in self?.updatePointer(force: true) }
        document.onInteractionChanged = { [weak self] active in self?.interactionChanged(active) }
        document.tileHitTest = { [weak self] point in
            guard let self else { return nil }
            let local = self.convert(point, from: self.document)
            return self.interactionTileIndex(at: local).map { self.tiles[$0] }
        }
        pageCanvas.wantsLayer = true
        addSubview(pageCanvas)
        pageCanvas.addSubview(scrolling)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
            tracking = area
            addTrackingArea(area)
        }
        super.updateTrackingAreas()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeMouseMonitors()
        cursorLayout = nil
        if window == nil { cancelResize(); stopAnimations(); cancelPageMotion(); return }
        needsLayout = true
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.updatePointer()
            return event
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in self?.updatePointer() }
        updateMousePassthrough()
    }

    override func layout() {
        super.layout()
        guard let geometry = currentGeometry else { return }
        let offset = layoutScrollOffset ?? scrollOffset
        pageCanvas.frame = bounds
        if page == .tools || pagingProgress != nil { prepareToolSurface() }
        scrolling.frame = backingAlignedRect(geometry.viewportRect, options: [.alignAllEdgesOutward])
        scrolling.layoutSubtreeIfNeeded()
        let clip = scrolling.contentView.bounds.size
        let proposed = geometry.documentSize
        let overflow = geometry.scrollRange > 0.001
        scrolling.allowsHorizontalScrolling = overflow
        if geometry.edge.isHorizontal {
            document.frame.size = NSSize(width: overflow ? max(proposed.width, clip.width) : clip.width, height: clip.height)
        } else {
            document.frame.size = NSSize(width: clip.width, height: overflow ? max(proposed.height, clip.height) : clip.height)
        }
        restoreScrollOffset(offset, geometry: geometry)
        let bodyInDocument = document.convert(backdropFrame, from: self)
        emptyLabel?.frame = NSRect(x: bodyInDocument.minX + 6, y: bodyInDocument.midY - 9,
                                  width: max(20, bodyInDocument.width - 12), height: 18)
        refreshResizeCursors()
    }

    func populate(entries: [DockEntry], groupID: UUID? = nil, store: AppStore, maxWidth: CGFloat,
                  presentation supplied: DockPresentation? = nil, preservingOffset offset: CGFloat = 0,
                  configure: (DockTile) -> Void) -> NSSize {
        cancelResize()
        cancelPageMotion()
        stopAnimations()
        document.subviews.forEach { $0.removeFromSuperview() }
        tiles = []; divider = nil; emptyLabel = nil
        containerLayout = nil
        interactionDepth = 0
        waitingForMouseRelease = false
        isGroup = groupID != nil
        pageSettings = store
        var resolved = supplied ?? store.presentation(for: nil, group: isGroup)
        resolved.maximumLength = min(resolved.maximumLength, max(1, maxWidth))
        artworkBounds = store.contentBounds(for: entries)
        if resolved.style.spacingPercent != nil { resolved.style.contentBounds = artworkBounds }
        presentation = resolved
        dividerIndex = !isGroup && store.pinnedCount > 0 && store.pinnedCount < entries.count ? store.pinnedCount : nil
        for entry in entries {
            let tile = DockTile(entry: entry, groupID: groupID, store: store, size: resolved.style.iconSize)
            tile.onInteractionChanged = { [weak self] active in self?.interactionChanged(active) }
            configure(tile)
            document.addSubview(tile)
            tiles.append(tile)
        }
        if dividerIndex != nil {
            let line = NSBox(); line.boxType = .separator
            document.addSubview(line); divider = line
        }
        if entries.isEmpty {
            let label = NSTextField(labelWithString: emptyMessage)
            label.textColor = .secondaryLabelColor
            label.font = .systemFont(ofSize: 11)
            label.alignment = .center
            document.addSubview(label); emptyLabel = label
        }
        return installBaseGeometry(preservingOffset: offset)
    }

    private var emptyMessage: String {
        isGroup ? L("将应用拖到这里", "Drag apps here") : L("拖入应用，开始整理", "Drag apps here to organize them")
    }

    /// Refresh group drawings in place. A different silhouette also changes optical
    /// spacing, provided this strip currently lays out its icons by visible bounds.
    func refreshFolderArtwork(contentBounds: CGRect) -> Bool {
        var boundsChanged = false
        for (index, tile) in tiles.enumerated() where tile.entry.isGroup {
            tile.needsDisplay = true
            if artworkBounds[index] != contentBounds {
                artworkBounds[index] = contentBounds
                boundsChanged = true
            }
        }
        if boundsChanged, presentation?.style.spacingPercent == nil {
            // Legacy spacing keeps the same longitudinal slots, but running
            // indicators must follow the new folder silhouette as well.
            _ = installBaseGeometry(preservingOffset: scrollOffset)
        }
        return boundsChanged
    }

    func refreshLanguage() {
        refreshPageAccessibility()
        emptyLabel?.stringValue = emptyMessage
        tiles.forEach { $0.refreshBadge() }
    }

    /// Geometry-only update: keep existing tiles and the active resize gesture alive.
    @discardableResult
    func updatePresentation(_ value: DockPresentation) -> NSSize {
        var value = value
        if value.style.spacingPercent != nil { value.style.contentBounds = artworkBounds }
        guard value != presentation else { return frame.size }
        let offset = scrollOffset
        if value.edge != presentation?.edge || !value.canResize { cancelResize() }
        cancelPageMotion()
        stopAnimations()
        presentation = value
        return installBaseGeometry(preservingOffset: offset)
    }

    private func installBaseGeometry(preservingOffset offset: CGFloat) -> NSSize {
        targetNeedsUpdate = false
        targetScrollOffset = offset
        let base = makeGeometry(focus: nil, offset: offset)
        baseGeometry = base; currentGeometry = base; targetGeometry = base
        apply(base, preservingScrollOffset: offset)
        return base.canvasSize
    }

    private func restoreScrollOffset(_ offset: CGFloat, geometry: DockGeometry) {
        let point = geometry.scrollOrigin(forCanonicalOffset: offset, actualDocumentSize: document.frame.size,
                                          actualViewportSize: scrolling.contentView.bounds.size)
        if scrolling.contentView.bounds.origin != point { scrolling.contentView.scroll(to: point) }
        // Keep AppKit's pixel-aligned clipping and native wheel behavior. Its
        // rounded viewport and scroll origin are rendering details, not a user
        // scroll: retain their remainders in canonical document coordinates.
        let actual = scrolling.contentView.bounds.origin
        scrollOriginRemainder = NSPoint(x: point.x - actual.x, y: point.y - actual.y)
        let viewport = convert(scrolling.contentView.bounds, from: scrolling.contentView)
        document.setBoundsOrigin(NSPoint(x: viewport.minX - geometry.viewportRect.minX + scrollOriginRemainder.x,
                                         y: viewport.minY - geometry.viewportRect.minY + scrollOriginRemainder.y))
    }

    func stopAnimations() {
        displayLink?.invalidate(); displayLink = nil; animationTarget = nil
        targetNeedsUpdate = false
        animationTiming.pause(); focusIndex = nil; lastMousePoint = nil
        terminalIndex = nil; terminalDisplacement = 0; terminalAnchor = nil
        changeHoveredIndex(nil)
    }

    func resetMagnification() {
        if resizeSession != nil { cancelResize() }
        stopAnimations(); interactionDepth = 0; waitingForMouseRelease = false
        guard let baseGeometry else { return }
        currentGeometry = baseGeometry; targetGeometry = baseGeometry; apply(baseGeometry)
    }

    override func mouseEntered(with event: NSEvent) { updatePointer(); updateResizeCursor() }
    override func mouseMoved(with event: NSEvent) { updatePointer(); updateResizeCursor() }
    override func cursorUpdate(with event: NSEvent) { updateResizeCursor() }

    private func updateResizeCursor() {
        guard let window else { return }
        if pointerIsOccluded?(NSEvent.mouseLocation) == true {
            if ownsResizeCursor { NSCursor.arrow.set(); ownsResizeCursor = false }
            return
        }
        let local = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        if let handle = resizeSession?.handle ?? resizeHandle(at: local), let edge = presentation?.edge {
            DockResizeCursor.cursor(for: handle, edge: edge).set()
            ownsResizeCursor = true
        } else if ownsResizeCursor {
            NSCursor.arrow.set()
            ownsResizeCursor = false
        }
    }
    override func mouseExited(with event: NSEvent) {
        guard interactionDepth == 0, resizeSession == nil, let window else { return }
        updateResizeCursor()
        let local = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        if !bounds.contains(local) { updatePointer(force: true) }
    }

    func containsInteractivePoint(_ point: NSPoint) -> Bool {
        backdropFrame.contains(point) || (page == .apps && pagingProgress == nil && interactionTileIndex(at: point) != nil)
            || resizeHandle(at: point) != nil
    }

    private func tileIndex(at local: NSPoint) -> Int? {
        guard scrolling.frame.contains(local), let geometry = currentGeometry else { return nil }
        let point = document.convert(local, from: self)
        let transform = geometry.documentTransform
        return geometry.canonicalHitFrames.firstIndex { transform.rectToPhysical($0).contains(point) }
    }

    private func interactionTileIndex(at local: NSPoint) -> Int? {
        guard let index = tileIndex(at: local) else { return nil }
        if backdropFrame.contains(local) { return index }
        let tile = tiles[index]
        return tile.visibleContentBounds.contains(tile.convert(local, from: self)) ? index : nil
    }

    func updateMousePassthrough() { updateMousePassthrough(at: NSEvent.mouseLocation) }
    func updateMousePassthrough(at global: NSPoint) {
        guard resizeSession == nil, interactionDepth == 0, !scrubbing, pagingProgress == nil, let window else { return }
        if pointerIsOccluded?(global) == true { window.ignoresMouseEvents = true; return }
        let local = convert(window.convertPoint(fromScreen: global), from: nil)
        let passThrough = !containsInteractivePoint(local)
        if window.ignoresMouseEvents != passThrough { window.ignoresMouseEvents = passThrough }
    }
    private func removeMouseMonitors() {
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        localMouseMonitor = nil; globalMouseMonitor = nil
    }
    deinit {
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard containsInteractivePoint(local) else { return nil }
        if scrubbing || pagingProgress != nil || resizeHandle(at: local) != nil { return self }
        if page == .tools, let view = toolsSurface?.view {
            return view.hitTest(pageCanvas.convert(local, from: self)) ?? self
        }
        if let index = interactionTileIndex(at: local) { return tiles[index] }
        return self
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { page == .apps ? document.draggingEntered(sender) : [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { page == .apps ? document.draggingUpdated(sender) : [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { document.draggingExited(sender) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { page == .apps && document.prepareForDragOperation(sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { page == .apps && document.performDragOperation(sender) }
    override func scrollWheel(with event: NSEvent) { if page == .apps && resizeSession == nil { scrolling.scrollWheel(with: event) } }
    override func rightMouseDown(with event: NSEvent) { showContextMenu(event) }

    private func resizeHandle(at local: NSPoint) -> DockResizeHandle? {
        guard !isGroup, let p = presentation, p.canResize, onResizeEnded != nil,
              resizeInteractionAllowed?() != false else { return nil }
        if let window {
            let global = window.convertPoint(toScreen: convert(local, to: nil))
            guard pointerIsOccluded?(global) != true else { return nil }
        }
        return DockResizePolicy.handle(at: local, backdrop: backdropFrame, edge: p.edge,
                                       edgeBand: 6, cornerBand: max(16, min(32, p.style.barThickness * 0.56)))
    }

    func refreshResizeCursors() {
        guard let p = presentation else { return }
        let state = CursorLayout(frame: backdropFrame, edge: p.edge,
            enabled: !isGroup && p.canResize && onResizeEnded != nil && resizeInteractionAllowed?() != false)
        guard state != cursorLayout else { return }
        cursorLayout = state
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard !isGroup, let p = presentation, p.canResize, onResizeEnded != nil,
              resizeInteractionAllowed?() != false else { return }
        let body = backdropFrame
        let length = p.edge.isHorizontal ? body.width : body.height
        let depth = p.edge.isHorizontal ? body.height : body.width
        let transform = DockAxisTransform(edge: p.edge, length: length, thickness: depth)
        let corner: CGFloat = max(8, min(16, depth * 0.28))
        let regions: [(DockResizeHandle, CGRect)] = [
            (.leading, CGRect(x: -3, y: 0, width: 6, height: depth)),
            (.trailing, CGRect(x: length - 3, y: 0, width: 6, height: depth)),
            (.inward, CGRect(x: 0, y: depth - 3, width: length, height: 6)),
            (.leadingCorner, CGRect(x: -corner, y: depth - corner, width: corner * 2, height: corner * 2)),
            (.trailingCorner, CGRect(x: length - corner, y: depth - corner, width: corner * 2, height: corner * 2))
        ]
        for (handle, canonical) in regions {
            let rect = transform.rectToPhysical(canonical).offsetBy(dx: body.minX, dy: body.minY).intersection(bounds)
            if !rect.isEmpty { addCursorRect(rect, cursor: DockResizeCursor.cursor(for: handle, edge: p.edge)) }
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { showContextMenu(event); return }
        guard let window, let p = presentation else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        let local = convert(event.locationInWindow, from: nil)
        guard let handle = resizeHandle(at: local) else { return }
        let appIndex = page == .apps && pagingProgress == nil ? interactionTileIndex(at: local) : nil
        let clickTile = appIndex.map { tiles[$0] }.flatMap { tile in
            tile.visibleContentBounds.contains(tile.convert(local, from: self)) ? tile : nil
        }
        let lengthOnly = handle == .leading || handle == .trailing
        let bounds = lengthOnly ? (p.lengthResizeBounds ?? p.resizeBounds) : p.resizeBounds
        resizeSession = ResizeSession(point: point, handle: handle, edge: p.edge,
            sizing: p.requestedManualSizing, bounds: bounds, clickTile: clickTile,
            proposed: p.requestedManualSizing)
    }

    override func mouseDragged(with event: NSEvent) {
        guard var session = resizeSession else { return }
        let point = NSEvent.mouseLocation
        let delta = CGSize(width: point.x - session.point.x, height: point.y - session.point.y)
        guard session.started || hypot(delta.width, delta.height) >= 2 else { return }
        if !session.started {
            session.started = true; resizeSession = session
            interactionChanged(true)
            onResizeBegan?()
        }
        guard resizeSession != nil else { return }
        session.proposed = DockResizePolicy.propose(start: session.sizing, handle: session.handle,
                                                   edge: session.edge, screenDelta: delta, bounds: session.bounds)
        resizeSession = session
        DockResizeCursor.cursor(for: session.handle, edge: session.edge).set()
        ownsResizeCursor = true
        onResizeChanged?(session.proposed)
    }

    override func mouseUp(with event: NSEvent) {
        guard let session = resizeSession else { return }
        resizeSession = nil
        if session.started {
            onResizeEnded?(session.proposed)
            interactionChanged(false)
            updateResizeCursor()
            window?.invalidateCursorRects(for: self)
        } else if let tile = session.clickTile, let window {
            let local = tile.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            if tile.visibleContentBounds.contains(local) { tile.onPress?() }
        }
    }

    func cancelResize() {
        guard let session = resizeSession else { return }
        resizeSession = nil
        if session.started {
            onResizeEnded?(nil)
            interactionDepth = max(0, interactionDepth - 1)
            NSCursor.arrow.set()
            ownsResizeCursor = false
            window?.invalidateCursorRects(for: self)
        }
    }

    private func showContextMenu(_ event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        // Resize handles take hit-testing priority, but secondary clicks on
        // an icon crossing that edge still belong to the application menu.
        if page == .apps, let index = interactionTileIndex(at: local) {
            tiles[index].rightMouseDown(with: event)
            return
        }
        guard backdropFrame.contains(local), settingsAction != nil else { return }
        interactionChanged(true); defer { interactionChanged(false) }
        let menu = NSMenu()
        if toolsSurface != nil {
            menu.addAction(page == .apps ? L("显示工具页", "Show Tools Page") : L("显示应用页", "Show Apps Page")) { [weak self] in
                guard let self else { return }
                self.setShelfPage(self.page.other)
            }
        }
        menu.addAction(L("DualDock 设置…", "DualDock Settings…")) { [weak self] in self?.settingsAction?() }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func makeGeometry(focus: CGFloat?, offset: CGFloat? = nil) -> DockGeometry {
        guard let p = presentation else {
            return .make(count: 0, edge: .bottom,
                         style: .init(iconSize: 48, barThickness: 66, gap: 14, leadingPadding: 6, trailingPadding: 6), maximumLength: 240)
        }
        var style = p.style
        style.contentBounds = artworkBounds
        return .make(count: tiles.count, edge: p.edge, style: style, maximumLength: p.maximumLength,
                     fixedLength: p.fixedLength, focusIndex: focus, dividerIndex: dividerIndex,
                     scrollOffset: offset ?? scrollOffset, terminalAnchor: terminalAnchor, resizeMargin: p.resizeMargin)
    }

    private func updatePointer(force: Bool = false) {
        guard window?.isVisible == true else { return }
        updatePointer(at: NSEvent.mouseLocation, buttonsPressed: NSEvent.pressedMouseButtons != 0, force: force)
    }
    func updatePointer(at global: NSPoint, buttonsPressed: Bool, force: Bool = false) {
        guard resizeSession == nil, interactionDepth == 0, let window, let geometry = currentGeometry else { return }
        updateMousePassthrough(at: global)
        guard page == .apps, !scrubbing, pagingProgress == nil else { return }
        if pointerIsOccluded?(global) == true { pauseForPointerOcclusion(); return }
        if buttonsPressed {
            if focusIndex != nil || baseGeometry.map({ geometry.maximumDifference(from: $0) > 0.08 }) == true {
                waitingForMouseRelease = true; startAnimation()
            }
            return
        }
        if !force, let previous = lastMousePoint, hypot(global.x - previous.x, global.y - previous.y) < 0.05 { return }
        lastMousePoint = global
        let local = convert(window.convertPoint(fromScreen: global), from: nil)
        if resizeHandle(at: local) != nil {
            // Cursor feedback only; do not collapse or grow icons while the
            // pointer is aiming at a resize edge.
            changeHoveredIndex(nil); displayLink?.isPaused = true; animationTiming.pause()
            return
        }
        changeHoveredIndex(tileIndex(at: local))
        let previousFocus = focusIndex
        let previousAnchor = terminalAnchor
        if !isGroup, (presentation?.style.magnificationScale ?? 1) > 1,
           scrolling.frame.contains(local), let baseGeometry {
            let point = document.convert(local, from: self)
            focusIndex = geometry.magnificationFocus(at: point, basedOn: baseGeometry)
            updateTerminalAnchor(pointer: geometry.documentPointToCanonical(point).x, geometry: geometry, base: baseGeometry)
        } else {
            focusIndex = nil
            terminalIndex = nil; terminalDisplacement = 0; terminalAnchor = nil
        }
        let offset = scrollOffset
        if focusIndex != previousFocus || terminalAnchor != previousAnchor ||
            (focusIndex != nil && offset != targetScrollOffset) {
            // Pointer events can outnumber display refreshes. Rebuild the wave
            // once at the next tick using the latest focus and scroll position.
            targetNeedsUpdate = true
            targetScrollOffset = offset
        }
        if targetNeedsUpdate || (animationTiming.isRunning == false &&
            targetGeometry.map { geometry.maximumDifference(from: $0) > 0.08 } == true) {
            startAnimation()
        }
    }

    private func updateWaveTarget() {
        guard targetNeedsUpdate else { return }
        targetNeedsUpdate = false
        targetGeometry = focusIndex == nil ? baseGeometry : makeGeometry(focus: focusIndex, offset: targetScrollOffset)
    }

    private func updateTerminalAnchor(pointer: CGFloat, geometry: DockGeometry, base: DockGeometry) {
        let count = base.canonicalFocusFrames.count
        guard count > 0, let focusIndex, focusIndex <= 0 || focusIndex >= CGFloat(count - 1) else {
            terminalIndex = nil; terminalDisplacement = 0; terminalAnchor = nil
            return
        }
        let index = focusIndex <= 0 ? 0 : count - 1
        let direction: CGFloat = index == 0 ? -1 : 1
        let center = base.canonicalFocusFrames[index].midX
        if terminalIndex != index {
            // Keep a displaced end icon under a pointer arriving from the
            // opposite end, but do not turn later outward movement into a drag.
            terminalDisplacement = max(0, direction * (geometry.canonicalFocusFrames[index].midX - center))
        }
        terminalIndex = index
        terminalDisplacement = min(terminalDisplacement, max(0, direction * (pointer - center)))
        terminalAnchor = center + direction * terminalDisplacement
    }

    private func changeHoveredIndex(_ index: Int?) {
        guard hoveredIndex != index else { return }
        if let old = hoveredIndex, tiles.indices.contains(old) { tiles[old].setHovered(false) }
        hoveredIndex = index
        if let index, tiles.indices.contains(index) {
            let tile = tiles[index]
            document.addSubview(tile, positioned: .above, relativeTo: nil)
            tile.setHovered(true)
        }
    }
    private func interactionChanged(_ active: Bool) {
        interactionDepth = max(0, interactionDepth + (active ? 1 : -1))
        if active { displayLink?.isPaused = true; animationTiming.pause(); changeHoveredIndex(nil) }
        else if interactionDepth == 0 { updatePointer(force: true); startAnimation() }
    }
    private func startAnimation() {
        guard !holdsMagnification, page == .apps, pagingProgress == nil, interactionDepth == 0, window != nil else { return }
        if isGroup || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            updateWaveTarget()
            if let targetGeometry { currentGeometry = targetGeometry; apply(targetGeometry) }
            displayLink?.isPaused = true; animationTiming.pause(); return
        }
        if displayLink == nil {
            let proxy = DockAnimationTarget(self); animationTarget = proxy
            let link = self.displayLink(target: proxy, selector: #selector(DockAnimationTarget.tick(_:)))
            link.add(to: .main, forMode: .common); displayLink = link
        }
        animationTiming.resume(); displayLink?.isPaused = false
    }
    fileprivate func animationTick(_ link: CADisplayLink) {
        advanceAnimation(at: link.timestamp, pointer: NSEvent.mouseLocation,
                         buttonsPressed: NSEvent.pressedMouseButtons != 0)
    }

    /// The display-link callback supplies time and input explicitly so animation
    /// frames can also be replayed without sending events to the desktop.
    func advanceAnimation(at timestamp: TimeInterval, pointer: NSPoint, buttonsPressed: Bool) {
        guard !holdsMagnification, resizeSession == nil, interactionDepth == 0, let geometry = currentGeometry else {
            displayLink?.isPaused = true; animationTiming.pause(); return
        }
        if pointerIsOccluded?(pointer) == true { pauseForPointerOcclusion(); updateMousePassthrough(at: pointer); return }
        if buttonsPressed { waitingForMouseRelease = true; animationTiming.pause(); return }
        if waitingForMouseRelease {
            waitingForMouseRelease = false
            updatePointer(at: pointer, buttonsPressed: false, force: true)
            return
        }
        updateWaveTarget()
        guard let targetGeometry else { return }
        let fraction = animationTiming.fraction(at: timestamp, returningToRest: focusIndex == nil)
        let remaining = geometry.maximumDifference(from: targetGeometry)
        let next = remaining < 0.08 ? targetGeometry : geometry.interpolated(to: targetGeometry, fraction: fraction)
        currentGeometry = next; apply(next, pointer: pointer)
        if remaining < 0.08 { displayLink?.isPaused = true; animationTiming.pause(); refreshHoveredIndex(at: pointer) }
    }
    private func refreshHoveredIndex(at global: NSPoint = NSEvent.mouseLocation) {
        guard page == .apps, pagingProgress == nil, resizeSession == nil, interactionDepth == 0, let window else { return }
        if pointerIsOccluded?(global) == true { pauseForPointerOcclusion(); updateMousePassthrough(); return }
        let local = convert(window.convertPoint(fromScreen: global), from: nil)
        changeHoveredIndex(resizeHandle(at: local) == nil ? tileIndex(at: local) : nil)
        updateMousePassthrough()
    }
    private func pauseForPointerOcclusion() {
        displayLink?.isPaused = true; animationTiming.pause(); lastMousePoint = nil; changeHoveredIndex(nil)
    }
    private func apply(_ value: DockGeometry, pointer: NSPoint? = nil, preservingScrollOffset offset: CGFloat? = nil) {
        let container = ContainerLayout(canvasSize: value.canvasSize, documentSize: value.documentSize,
            viewport: value.viewportRect, backdrop: value.backdropRect, thickness: value.barThickness)
        let containerChanged = containerLayout != container
        if containerChanged {
            containerLayout = container
            frame.size = value.canvasSize
            backdrop.frame = value.backdropRect
            backdrop.layer?.cornerRadius = min(18, value.barThickness * 0.28)
        }
        let transform = value.documentTransform
        let baseSize = presentation?.style.iconSize ?? 48
        let optical = presentation?.style.spacingPercent != nil
        for index in tiles.indices {
            tiles[index].applyGeometry(frame: transform.rectToPhysical(value.canonicalTileFrames[index]),
                iconFrame: transform.rectToPhysical(value.canonicalIconFrames[index]),
                dotFrame: transform.rectToPhysical(value.canonicalDotFrames[index]),
                baseIconSize: baseSize, edge: value.edge,
                contentFrame: transform.rectToPhysical(value.canonicalContentFrames[index]),
                hitFrame: transform.rectToPhysical(value.canonicalHitFrames[index]), optical: optical,
                indicatorTransform: transform, indicatorContent: transform.rectToPhysical(value.canonicalIndicatorContent(at: index)))
        }
        divider?.frame = value.dividerFrame ?? .zero
        desiredWidth = value.bodyLength
        if containerChanged {
            layoutScrollOffset = offset
            needsLayout = true
            layoutSubtreeIfNeeded()
            layoutScrollOffset = nil
            scrolling.reflectScrolledClipView(scrolling.contentView)
        } else {
            if let offset {
                restoreScrollOffset(offset, geometry: value)
                scrolling.reflectScrolledClipView(scrolling.contentView)
            }
            // Fixed bar dimensions can stay constant while the card scale changes.
            if page == .tools { prepareToolSurface() }
        }
        updateMousePassthrough(at: pointer ?? NSEvent.mouseLocation)
    }
}

/// The panel hosts either native controls or a SwiftUI hierarchy behind this
/// small interface. Input and page transitions do not depend on widget types.
@MainActor
struct DockShelfSurface {
    let view: NSView
    var dismissDetails: () -> Void = {}
    let update: (DockEdge, CGFloat) -> Void
}

extension DockStripView {
    func installTools(_ surface: DockShelfSurface, initialPage: DockShelfPage) {
        guard toolsSurface == nil else { return }
        toolsSurface = surface
        let view = surface.view
        view.wantsLayer = true
        view.autoresizingMask = []
        pageCanvas.addSubview(view)
        scrolling.wantsLayer = true
        page = initialPage
        refreshPageAccessibility()
        finishPageTransition()
        needsLayout = true
    }

    var hasTools: Bool { toolsSurface != nil }

    func cancelPageMotion() {
        gesture = DockShelfGesture()
        if pagingProgress != nil || scrubbing { finishPageTransition() }
    }

    private func refreshPageAccessibility() {
        guard hasTools else { return }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(page == .apps ? L("应用页", "Apps Page") : L("工具页", "Tools Page"))
        let action = NSAccessibilityCustomAction(name: page == .apps
            ? L("显示工具页", "Show Tools Page") : L("显示应用页", "Show Apps Page")) { [weak self] in
            guard let self, self.resizeSession == nil, self.interactionDepth == 0 else { return false }
            self.setShelfPage(self.page.other)
            return true
        }
        setAccessibilityCustomActions([action])
    }

    func routeShelfScroll(_ event: NSEvent) -> Bool {
        guard hasTools, !isGroup, let presentation else { return false }
        let phase: DockShelfGesture.Phase
        if !event.momentumPhase.isEmpty { phase = .momentum }
        else if !event.hasPreciseScrollingDeltas || event.phase.isEmpty { phase = .wheel }
        else if event.phase.contains(.cancelled) { phase = .cancelled }
        else if event.phase.contains(.ended) { phase = .ended }
        else if event.phase.contains(.began) { phase = .began }
        else if event.phase.contains(.changed) { phase = .changed }
        else { return false }

        let horizontal = presentation.edge.isHorizontal
        // NSEvent deltas are scroll deltas. Undo the system preference for
        // physical finger travel. Either cross-axis direction pages through the
        // loop; along-edge scrolling stays native.
        let sign: CGFloat = event.isDirectionInvertedFromDevice ? -1 : 1
        let across = (horizontal ? event.scrollingDeltaY : event.scrollingDeltaX) * sign
        let along = horizontal ? event.scrollingDeltaX : event.scrollingDeltaY
        let local = convert(event.locationInWindow, from: nil)
        let inside = scrubbing || containsInteractivePoint(local)
        let covered = window.map { pointerIsOccluded?($0.convertPoint(toScreen: event.locationInWindow)) == true } ?? false
        let dragging = window?.isVisible == true && NSEvent.pressedMouseButtons != 0
        let allowed = inside && !covered && resizeSession == nil && interactionDepth == 0 &&
            event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty &&
            !dragging && canStartPaging?() != false
        let result = gesture.update(phase: phase, along: along, across: across,
                                    travel: DockPageTransition.trackingDistance(thickness: presentation.style.barThickness),
                                    page: page, enabled: allowed, displayedPosition: displayedPagePosition,
                                    committedPosition: pageSettlement == nil ? page.position : pagingProgress)
        switch result {
        case .pass: return false
        case .consume: return true
        case .preview(let fraction):
            if !scrubbing {
                toolsSurface?.dismissDetails()
                onPageMotionBegan?()
                resetMagnification()
                scrubbing = true
            }
            if pageTransition != .instant { showPageProgress(fraction, style: pageTransition) }
            return true
        case .settle(let next, let position):
            settlePage(next, at: position, animated: true)
            return true
        }
    }

    private var pageTransition: DockPageTransition {
        (pageSettings?.configuration.pageTransition ?? .slide)
            .effective(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    /// Sample the same cubic ease-out used by the compositor. A second gesture
    /// or a menu reversal must start at what is on screen, even between frames.
    private var displayedPagePosition: CGFloat {
        let end = pagingProgress ?? page.position
        guard let settle = pageSettlement else { return end }
        return DockPageTransition.settledPosition(from: settle.from, to: end,
            fraction: (CACurrentMediaTime() - settle.startTime) / settle.duration)
    }

    func setShelfPage(_ next: DockShelfPage, animated: Bool = true) {
        if scrubbing { gesture = DockShelfGesture() }
        // A menu or accessibility action has no swipe direction. Return by the
        // shortest route from the visible frame when interrupting a transition.
        let from = displayedPagePosition
        let end = next.position + 2 * ((from - next.position) / 2).rounded(.toNearestOrEven)
        settlePage(next, at: end, animated: animated)
    }

    private func settlePage(_ next: DockShelfPage, at end: CGFloat, animated: Bool) {
        guard let toolsSurface else { return }
        let from = displayedPagePosition
        let style = pageTransition
        let wasScrubbing = scrubbing
        scrubbing = false
        if next != page {
            if !wasScrubbing {
                toolsSurface.dismissDetails()
                if pagingProgress == nil { onPageMotionBegan?(); resetMagnification() }
            }
            page = next
            refreshPageAccessibility()
            onPageChanged?(next)
        }
        let duration = style.duration(remaining: abs(end - from))
        guard animated, window?.isVisible == true, duration > 0.016 else {
            finishPageTransition()
            return
        }

        showPageProgress(from, style: style, toward: end)
        let generation = transitionID
        let startTime = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in
                guard let self, generation == self.transitionID else { return }
                self.finishPageTransition()
            }
        }
        // In a rapid second swipe the previous page may still be partially
        // visible at release. Split at the seam so the offscreen layer can
        // re-enter from the other side without crossing the visible Dock.
        let boundary = from < end ? floor(from) + 1 : ceil(from) - 1
        let crossesBoundary = min(from, end) < boundary && boundary < max(from, end)
        let stops = crossesBoundary ? [from, boundary, end] : [from, end]
        for (view, content) in [(scrolling as NSView, DockShelfPage.apps), (toolsSurface.view, .tools)] {
            guard let layer = view.layer else { continue }
            var animations: [CAAnimation] = []
            for (start, stop) in zip(stops, stops.dropFirst()) {
                let source = pageCoordinate(content, at: start, toward: stop)
                let initial = style.visual(displacement: start - source)
                let target = style.visual(displacement: stop - source)
                let segmentStart = duration * ((start - from) / (end - from))
                let segmentDuration = duration * ((stop - start) / (end - from))
                let targetTransform = shelfTransform(target.offset)
                if initial.offset != target.offset {
                    let move = CABasicAnimation(keyPath: "transform")
                    move.fromValue = NSValue(caTransform3D: shelfTransform(initial.offset))
                    move.toValue = NSValue(caTransform3D: targetTransform)
                    move.beginTime = segmentStart
                    move.duration = segmentDuration
                    animations.append(move)
                }
                if initial.opacity != target.opacity {
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = initial.opacity
                    fade.toValue = target.opacity
                    fade.beginTime = segmentStart
                    fade.duration = segmentDuration
                    animations.append(fade)
                }
                layer.transform = targetTransform
                layer.opacity = target.opacity
            }
            let group = CAAnimationGroup()
            group.animations = animations
            group.duration = duration
            group.beginTime = layer.convertTime(startTime, from: nil)
            group.timingFunction = CAMediaTimingFunction(controlPoints: 1.0 / 3.0, 1, 2.0 / 3.0, 1)
            layer.add(group, forKey: "dualdock.page")
        }
        pagingProgress = end
        pageSettlement = (from, startTime, duration)
        CATransaction.commit()
    }

    private func prepareToolSurface() {
        guard let surface = toolsSurface, let p = presentation else { return }
        surface.update(p.edge, p.style.iconSize)
        let rect = backdropFrame.insetBy(dx: 3, dy: 3)
        if surface.view.frame != rect { surface.view.frame = rect }
    }

    private func shelfTransform(_ displacement: CGFloat) -> CATransform3D {
        if presentation?.edge.isHorizontal != false {
            return CATransform3DMakeTranslation(0, displacement * backdropFrame.height, 0)
        }
        return CATransform3DMakeTranslation(-displacement * backdropFrame.width, 0, 0)
    }

    // Even positions hold Apps, odd positions hold Tools. At a boundary the
    // direction selects the side where the incoming (currently hidden) page starts.
    private func pageCoordinate(_ page: DockShelfPage, at position: CGFloat, toward target: CGFloat) -> CGFloat {
        let lower = target < position ? ceil(position) - 1 : floor(position)
        let leftPage: DockShelfPage = lower.truncatingRemainder(dividingBy: 2) == 0 ? .apps : .tools
        return leftPage == page ? lower : lower + 1
    }

    private func showPageProgress(_ position: CGFloat, style: DockPageTransition, toward target: CGFloat? = nil) {
        guard let toolsSurface else { return }
        transitionID &+= 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if pagingProgress == nil {
            prepareToolSurface()
            let clip = CAShapeLayer()
            clip.frame = pageCanvas.bounds
            let radius = min(18, (presentation?.style.barThickness ?? 66) * 0.28)
            clip.path = CGPath(roundedRect: backdropFrame, cornerWidth: radius, cornerHeight: radius, transform: nil)
            pageCanvas.layer?.mask = clip
        }
        for (view, content) in [(scrolling as NSView, DockShelfPage.apps), (toolsSurface.view, .tools)] {
            if pageSettlement != nil { view.layer?.removeAnimation(forKey: "dualdock.page") }
            let source = pageCoordinate(content, at: position, toward: target ?? position)
            let visual = style.visual(displacement: position - source)
            view.isHidden = false
            view.layer?.transform = shelfTransform(visual.offset)
            view.layer?.opacity = visual.opacity
        }
        pageSettlement = nil
        CATransaction.commit()
        pagingProgress = position
    }

    private func finishPageTransition() {
        transitionID &+= 1
        pagingProgress = nil
        pageSettlement = nil
        scrubbing = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in [scrolling as NSView, toolsSurface?.view].compactMap({ $0 }) {
            view.layer?.removeAnimation(forKey: "dualdock.page")
            view.layer?.transform = CATransform3DIdentity
            view.layer?.opacity = 1
        }
        if page == .tools { prepareToolSurface() }
        scrolling.isHidden = page == .tools
        toolsSurface?.view.isHidden = page == .apps
        pageCanvas.layer?.mask = nil
        CATransaction.commit()
        updateMousePassthrough()
    }
}

@MainActor
final class MenuAction: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func invoke() { handler() }
}

extension NSMenu {
    @MainActor
    func addAction(_ title: String, handler: @escaping () -> Void) {
        let action = MenuAction(handler)
        let item = NSMenuItem(title: title, action: #selector(MenuAction.invoke), keyEquivalent: "")
        item.target = action
        item.representedObject = action
        addItem(item)
    }
}
