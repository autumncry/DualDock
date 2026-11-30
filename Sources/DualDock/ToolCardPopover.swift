import AppKit
import DualDockCore
import SwiftUI

extension NSUserInterfaceItemIdentifier {
    static let focusTimerAnchor = Self("DualDock.FocusTimer.Anchor")
}

private struct ToolShelfEdgeKey: EnvironmentKey {
    static let defaultValue = DockEdge.bottom
}

extension EnvironmentValues {
    var toolShelfEdge: DockEdge {
        get { self[ToolShelfEdgeKey.self] }
        set { self[ToolShelfEdgeKey.self] = newValue }
    }
}

extension View {
    /// An inward-facing transient detail, anchored to this control's actual display.
    func toolCardPopover<Detail: View>(isPresented: Binding<Bool>, anchorID: NSUserInterfaceItemIdentifier? = nil,
                                       @ViewBuilder content: @escaping () -> Detail) -> some View {
        background(ToolCardAnchor(presented: isPresented, anchorID: anchorID, detail: content))
    }
}

@MainActor
final class DockToolDetailPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var onDismiss: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onDismiss?() }
    override func accessibilityPerformCancel() -> Bool { onDismiss?(); return true }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        identifier = .init("DualDock.ToolCardPanel")
        setAccessibilityRole(.popover)
        title = L("工具详情", "Tool details")
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
    }
}

private final class ToolCardAnchorView: NSView {
    // SwiftUI's non-clipping hosting views may report the whole scroll viewport
    // as visibleRect in each card's coordinates, including space outside its bounds.
    var visibleCardBounds: NSRect { bounds.intersection(visibleRect) }

    var geometryChanged: (() -> Void)?
    var invalidated: (() -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { geometryChanged?() }
    }
    override func setFrameOrigin(_ newOrigin: NSPoint) {
        let changed = newOrigin != frame.origin
        super.setFrameOrigin(newOrigin)
        if changed { geometryChanged?() }
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { invalidated?() }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidHide() {
        super.viewDidHide()
        invalidated?()
    }
}

private struct ToolCardAnchor<Detail: View>: NSViewRepresentable {
    @Binding var presented: Bool
    let anchorID: NSUserInterfaceItemIdentifier?
    let detail: () -> Detail

    func makeCoordinator() -> ToolCardPresenter { ToolCardPresenter() }

    func makeNSView(context: Context) -> ToolCardAnchorView {
        let view = ToolCardAnchorView()
        view.setAccessibilityElement(false)
        let controller = context.coordinator
        view.geometryChanged = { [weak controller] in controller?.schedulePlacement() }
        view.invalidated = { [weak controller] in controller?.anchorBecameHidden() }
        return view
    }

    func updateNSView(_ nsView: ToolCardAnchorView, context: Context) {
        nsView.identifier = anchorID
        let env = context.environment
        context.coordinator.update(anchor: nsView, edge: env.toolShelfEdge, presented: $presented) {
            AnyView(detail()
                .environment(\.dualDockLanguage, env.dualDockLanguage)
                .environment(\.locale, env.locale))
        }
    }

    static func dismantleNSView(_ nsView: ToolCardAnchorView, coordinator: ToolCardPresenter) {
        coordinator.close(updateBinding: false)
    }
}

@MainActor
private final class ToolCardPresenter {
    private weak var anchor: ToolCardAnchorView?
    private var edge = DockEdge.bottom
    private var binding: Binding<Bool>?
    private var content: (() -> AnyView)?
    private weak var owner: NSWindow?
    private var panel: DockToolDetailPanel?
    private var host: NSHostingController<AnyView>?
    private var scroll: NSScrollView?
    private var openScheduled = false
    private var placementScheduled = false
    private var naturalSize = CGSize.zero
    private var sessionID = 0
    private var eventMonitors: [Any] = []
    private var notifications: [(NotificationCenter, NSObjectProtocol)] = []
    private var menuDepth = 0

    func update(anchor: ToolCardAnchorView, edge: DockEdge, presented: Binding<Bool>, content: @escaping () -> AnyView) {
        self.anchor = anchor
        self.edge = edge
        self.binding = presented
        guard presented.wrappedValue else { close(updateBinding: false); return }
        self.content = content
        if let host {
            // Preserve the hosting controller and SwiftUI state on live data updates.
            host.rootView = measured(content())
            schedulePlacement()
        } else if !openScheduled {
            openScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.openScheduled else { return }
                self.openScheduled = false
                if self.binding?.wrappedValue == true { self.open() }
            }
        }
    }

    private func measured(_ contents: AnyView) -> AnyView {
        let id = sessionID
        return AnyView(contents.fixedSize()
            .background(GeometryReader { [weak self] proxy in
                Color.clear.onChange(of: proxy.size, initial: true) { [weak self] _, size in
                    guard let self, self.sessionID == id, size.width > 0, size.height > 0, self.naturalSize != size else { return }
                    self.naturalSize = size
                    self.schedulePlacement()
                }
            }))
    }

    private func open() {
        guard panel == nil, let anchor, let parent = anchor.window, !anchor.isHiddenOrHasHiddenAncestor,
              let content else { close(updateBinding: true); return }
        for case let other as DockToolDetailPanel in parent.childWindows ?? [] { other.onDismiss?() }

        sessionID &+= 1
        let panel = DockToolDetailPanel()
        panel.onDismiss = { [weak self] in self?.close(updateBinding: true) }
        panel.level = parent.level
        panel.appearance = parent.appearance
        let surface = NSVisualEffectView()
        surface.material = .popover
        surface.blendingMode = .behindWindow
        surface.state = .active
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 15
        surface.layer?.cornerCurve = .continuous
        surface.layer?.masksToBounds = true
        surface.layer?.borderWidth = 0.5
        surface.layer?.borderColor = NSColor.separatorColor.cgColor
        panel.contentView = surface

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.autoresizingMask = [.width, .height]
        surface.addSubview(scroll)

        let host = NSHostingController(rootView: measured(content()))
        host.sizingOptions = []
        scroll.documentView = host.view
        self.host = host
        self.scroll = scroll
        self.owner = parent
        self.panel = panel

        naturalSize = host.sizeThatFits(in: CGSize(width: 2048, height: 4096))
        guard place() else { close(updateBinding: true); return }
        observe(parent: parent, anchor: anchor)
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    func schedulePlacement() {
        guard panel != nil, !placementScheduled else { return }
        placementScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.placementScheduled else { return }
            self.placementScheduled = false
            if !self.place() { self.close(updateBinding: true) }
        }
    }

    private func place() -> Bool {
        guard let anchor, let parent = owner, parent === anchor.window,
              !anchor.isHiddenOrHasHiddenAncestor, let panel, let host, let scroll,
              naturalSize.width > 0, naturalSize.height > 0 else { return false }
        let local = anchor.visibleCardBounds
        guard !local.isEmpty else { return false }
        let card = parent.convertToScreen(anchor.convert(local, to: nil))
        var dock = card
        var ancestor = anchor.superview
        while let view = ancestor {
            if let strip = view as? DockStripView {
                guard strip.page == .tools else { return false }
                dock = parent.convertToScreen(strip.convert(strip.backdropFrame, to: nil))
                break
            }
            ancestor = view.superview
        }
        let display = NSScreen.screens.first { $0.frame.contains(CGPoint(x: card.midX, y: card.midY)) }
        // Leave deliberately offscreen parent windows (including test hosts) offscreen.
        let bounds = display?.visibleFrame ?? dock.insetBy(dx: -naturalSize.width - 24, dy: -naturalSize.height - 24)
        guard let frame = DockPopupPlacement.toolFrame(size: naturalSize, card: card, dock: dock, edge: edge,
                                                       visibleScreen: bounds) else { return false }
        if panel.frame != frame { panel.setFrame(frame, display: true, animate: false) }
        if scroll.frame.size != frame.size { scroll.frame = CGRect(origin: .zero, size: frame.size) }
        let document = CGSize(width: ceil(naturalSize.width), height: ceil(naturalSize.height))
        if scroll.hasVerticalScroller != (frame.height < document.height) { scroll.hasVerticalScroller = frame.height < document.height }
        if scroll.hasHorizontalScroller != (frame.width < document.width) { scroll.hasHorizontalScroller = frame.width < document.width }
        if host.view.frame.size != document { host.view.setFrameSize(document) }
        return true
    }

    func anchorBecameHidden() {
        guard panel != nil || openScheduled else { return }
        close(updateBinding: true)
    }

    private func observe(parent: NSWindow, anchor: NSView) {
        func watch(_ name: Notification.Name, object: AnyObject? = nil, center: NotificationCenter = .default,
                   _ action: @escaping @MainActor (ToolCardPresenter) -> Void) {
            let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            }
            notifications.append((center, token))
        }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
            watch(name, object: parent) { $0.schedulePlacement() }
        }
        if let clip = anchor.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            watch(NSView.boundsDidChangeNotification, object: clip) { $0.schedulePlacement() }
        }
        watch(NSWindow.willCloseNotification, object: parent) { $0.close(updateBinding: true) }
        watch(NSWindow.didChangeOcclusionStateNotification, object: parent) {
            if $0.owner?.isVisible == false { $0.close(updateBinding: true) }
        }
        watch(NSWorkspace.activeSpaceDidChangeNotification, center: NSWorkspace.shared.notificationCenter) {
            $0.close(updateBinding: true)
        }
        let startingApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let workspace = NSWorkspace.shared.notificationCenter
        let activation = workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] event in
            guard let application = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  application.processIdentifier != getpid(), application.processIdentifier != startingApp else { return }
            MainActor.assumeIsolated { self?.close(updateBinding: true) }
        }
        notifications.append((workspace, activation))
        watch(NSMenu.didBeginTrackingNotification) { $0.menuDepth += 1 }
        watch(NSMenu.didEndTrackingNotification) { $0.menuDepth = max(0, $0.menuDepth - 1) }

        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask.union(.keyDown), handler: { [weak self] event in
            guard let self, let panel = self.panel, self.menuDepth == 0, NSApp.modalWindow == nil else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 && (event.window === panel || event.window === parent) {
                    self.close(updateBinding: true)
                    return nil
                }
            } else {
                var window = event.window
                while let current = window {
                    if current === panel { return event }
                    window = current.parent
                }
                let source = self.anchor
                let sameCard = event.type == .leftMouseDown && event.window === parent &&
                    source.map { $0.visibleCardBounds.contains($0.convert(event.locationInWindow, from: nil)) } == true
                self.close(updateBinding: true)
                if sameCard { return nil }
            }
            return event
        }) { eventMonitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            self?.close(updateBinding: true)
        }) { eventMonitors.append(global) }
    }

    func close(updateBinding: Bool) {
        openScheduled = false
        placementScheduled = false
        content = nil
        for (center, token) in notifications { center.removeObserver(token) }
        notifications.removeAll()
        eventMonitors.forEach(NSEvent.removeMonitor)
        eventMonitors.removeAll()
        menuDepth = 0
        if let panel {
            sessionID &+= 1
            panel.parent?.removeChildWindow(panel)
            panel.onDismiss = nil
            panel.orderOut(nil)
            panel.contentView = nil
        }
        panel = nil; host = nil; scroll = nil; owner = nil
        naturalSize = .zero
        if updateBinding, binding?.wrappedValue == true { binding?.wrappedValue = false }
    }

}
