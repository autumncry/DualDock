import AppKit
import Combine
import DualDockCore
import SwiftUI

/// One reminder per timer, independent of which Dock page or Space is visible.
@MainActor
final class FocusReminderController {
    struct Placement {
        let displayID: String
        let card: CGRect
        let dock: CGRect
        let edge: DockEdge
        let visibleScreen: CGRect
    }

    struct Ring {
        let play: () -> Void
        let stop: () -> Void

        static func telephone() -> Ring {
            var url = Bundle.main.url(forResource: "FocusRing", withExtension: "wav")
            #if SWIFT_PACKAGE
            if url == nil { url = Bundle.module.url(forResource: "FocusRing", withExtension: "wav") }
            #endif
            let sound = url.flatMap { NSSound(contentsOf: $0, byReference: false) }
            return Ring(play: { if let sound { sound.play() } else { NSSound.beep() } },
                        stop: { sound?.stop() })
        }
    }

    private let metrics: LocalToolMetrics
    private let placement: (String?) -> Placement?
    private let ring: Ring
    private var subscriptions = Set<AnyCancellable>()
    private var placementTimer: Timer?
    private var presentedDisplay: String?
    private var cardSize: CGSize = .zero
    private(set) var panel: NSPanel?

    init(metrics: LocalToolMetrics, placement: @escaping (String?) -> Placement?, ring: Ring = .telephone()) {
        self.metrics = metrics
        self.placement = placement
        self.ring = ring
        metrics.focusReminderPublisher.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.update() }
            .store(in: &subscriptions)
        let wake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
        let clockChange = NotificationCenter.default.publisher(for: .NSSystemClockDidChange)
        wake.merge(with: clockChange).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.metrics.synchronizeFocusDeadline()
            self?.update()
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .dualDockLanguageDidChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self, let panel = self.panel else { return }
                self.installCard(in: panel)
                self.update()
            }.store(in: &subscriptions)
        update()
    }

    func stop() {
        subscriptions.removeAll()
        dismiss()
    }

    private func update() {
        guard metrics.focusReminderPending else { dismiss(); return }
        if metrics.takeFocusRing() { ring.play() }
        if placementTimer == nil {
            // A hidden Dock, a scrolled card, or a disconnected display can
            // change the anchor while a reminder awaits acknowledgement.
            let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.positionPanel() }
            }
            timer.tolerance = 0.08
            RunLoop.main.add(timer, forMode: .common)
            placementTimer = timer
        }
        positionPanel()
    }

    private func positionPanel() {
        guard metrics.focusReminderPending,
              let target = placement(presentedDisplay ?? metrics.focusDisplayID) else { return }
        let window = panel ?? createPanel()
        guard let rect = DockPopupPlacement.toolFrame(size: cardSize, card: target.card, dock: target.dock,
                                                      edge: target.edge, visibleScreen: target.visibleScreen) else { return }
        if window.frame != rect { window.setFrame(rect, display: true) }
        if !window.isVisible { window.orderFrontRegardless() }
        presentedDisplay = target.displayID
    }

    private func createPanel() -> NSPanel {
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        window.identifier = .init("DualDock.FocusReminder")
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isFloatingPanel = true
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary, .canJoinAllApplications]
        installCard(in: window)
        panel = window
        return window
    }

    private func installCard(in window: NSPanel) {
        window.title = L("专注时间到", "Focus session complete")
        let card = FocusReminderCard(language: .current, close: { [weak self] in
            self?.metrics.endFocus()
            self?.dismiss()
        }, restart: { [weak self] in
            guard let self, self.metrics.focusReminderPending else { return }
            self.metrics.toggleFocus(on: self.presentedDisplay)
            self.dismiss()
        })
        let view = FirstMouseReminderView(rootView: card)
        window.contentView = view
        cardSize = view.fittingSize
    }

    private func dismiss() {
        guard panel != nil || placementTimer != nil else { return }
        placementTimer?.invalidate()
        placementTimer = nil
        ring.stop()
        panel?.close()
        panel = nil
        presentedDisplay = nil
    }
}

private final class FirstMouseReminderView: NSHostingView<FocusReminderCard> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct FocusReminderCard: View {
    let language: AppLanguage
    let close: () -> Void
    let restart: () -> Void

    var body: some View {
        ToolCardPanel {
            ToolCardHeading(language("专注计时", "Focus Timer"), symbol: "timer", tint: .accentColor)
            Text(language("专注时间到", "Time’s up")).font(.system(size: 21, weight: .semibold))
            HStack(spacing: 8) {
                Button(language("关闭", "Close"), action: close)
                    .accessibilityIdentifier("DualDock.FocusReminder.Close")
                Button(language("重新计时", "Start again"), action: restart)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("DualDock.FocusReminder.Restart")
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(.separator, lineWidth: 0.5))
    }
}

extension DisplayCoordinator {
    func focusReminderPlacement(on preferred: String?) -> FocusReminderController.Placement? {
        let underPointer = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        guard let dock = docks.values.first(where: { $0.displayID == preferred })
                ?? underPointer.flatMap({ docks[Self.id($0)] })
                ?? NSScreen.main.flatMap({ docks[Self.id($0)] }) ?? docks.values.first,
              let edge = dock.strip.layoutGeometry?.edge else { return nil }
        let body = dock.panel.convertToScreen(dock.strip.convert(dock.strip.backdropFrame, to: nil))
        let screen = DockVisibilityController.fullscreenBounds(for: dock.screen)
        let anchor = dock.strip.page == .tools && dock.panel.isVisible
            ? Self.focusCardBounds(in: dock.strip, dock: body) : nil
        return .init(displayID: dock.displayID, card: anchor ?? body, dock: body, edge: edge, visibleScreen: screen)
    }

    private static func focusCardBounds(in view: NSView, dock: CGRect) -> CGRect? {
        guard !view.isHidden, let window = view.window else { return nil }
        if view.identifier == .focusTimerAnchor {
            let local = view.bounds.intersection(view.visibleRect)
            let visible = window.convertToScreen(view.convert(local, to: nil)).intersection(dock)
            return visible.isEmpty ? nil : visible
        }
        for child in view.subviews {
            if let rect = focusCardBounds(in: child, dock: dock) { return rect }
        }
        return nil
    }
}
