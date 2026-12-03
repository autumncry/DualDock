import SwiftUI
import DualDockCore

/// A single round trip in the settings preview. A new selection starts a new
/// run; the actual Dock's current page never participates in this clock.
struct ToolsPageTransitionDemo: Equatable {
    let style: DockPageTransition
    let start: TimeInterval
    private let hold: TimeInterval = 0.55
    private var leg: TimeInterval { style.duration(remaining: 1) }
    var duration: TimeInterval { leg * 2 + hold }

    func position(at time: TimeInterval) -> CGFloat {
        let elapsed = max(0, time - start)
        if elapsed < leg {
            return DockPageTransition.settledPosition(from: 0, to: 1, fraction: elapsed / leg)
        }
        if elapsed < leg + hold { return 1 }
        if elapsed < duration {
            return DockPageTransition.settledPosition(from: 1, to: 0, fraction: (elapsed - leg - hold) / leg)
        }
        return 0
    }
}

struct ToolsPageTransitionPreview: ViewModifier {
    let style: DockPageTransition
    let viewport: Namespace.ID
    let viewportWidth: CGFloat
    let height: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dualDockLanguage) private var language
    @State private var run: ToolsPageTransitionDemo?

    func body(content: Content) -> some View {
        TimelineView(.animation(paused: run == nil || run?.style == .instant)) { _ in
            let progress = run?.position(at: ProcessInfo.processInfo.systemUptime) ?? 0
            content
                .offset(y: offset(progress))
                .opacity(opacity(progress))
                .allowsHitTesting(run == nil)
                .overlay {
                    if run != nil {
                        // Keep the sample centred in the viewport even if the tools
                        // document was scrolled horizontally before the demo.
                        GeometryReader { geometry in
                            HStack(spacing: 8) {
                                ForEach(SettingsDockExample.apps) { app in
                                    Image(nsImage: DockToolArtwork.icon(at: URL(fileURLWithPath: app.path)))
                                        .resizable().frame(width: 40, height: 40)
                                }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(language("应用页示例", "Sample apps page"))
                            .accessibilityIdentifier("DualDock.Tools.PageTransition.SampleApps")
                            .position(x: viewportWidth / 2 - geometry.frame(in: .named(viewport)).minX,
                                      y: geometry.size.height / 2 + offset(progress - 1))
                            .opacity(opacity(progress - 1))
                        }
                        .allowsHitTesting(false)
                    }
                }
                .clipped()
        }
        .onChange(of: style) { _, newStyle in
            run = ToolsPageTransitionDemo(style: newStyle.effective(reduceMotion: reduceMotion),
                                          start: ProcessInfo.processInfo.systemUptime)
        }
        .task(id: run) {
            guard let current = run else { return }
            do { try await Task.sleep(for: .seconds(current.duration)) } catch { return }
            if run == current { run = nil }
        }
        .onChange(of: reduceMotion) { _, _ in run = nil }
        .onReceive(NotificationCenter.default.publisher(for: .dualDockSettingsDidClose)) { _ in run = nil }
        .onDisappear { run = nil }
    }

    // SwiftUI's y axis points down; the actual AppKit shelf moves inward/up.
    private func offset(_ displacement: CGFloat) -> CGFloat {
        -(run?.style.visual(displacement: displacement).offset ?? 0) * height
    }

    private func opacity(_ displacement: CGFloat) -> Double {
        guard let style = run?.style else { return 1 }
        if style == .instant { return displacement == 0 ? 1 : 0 }
        return Double(style.visual(displacement: displacement).opacity)
    }
}
