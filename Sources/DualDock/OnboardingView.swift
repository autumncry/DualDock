import SwiftUI

struct OnboardingView: View {
    @ObservedObject var store: AppStore
    let openSettings: (SettingsSection) -> Void
    let onFinish: () -> Void
    @State private var page = 0
    @Environment(\.dualDockLanguage) private var preferredLanguage
    @State private var changedLanguage: AppLanguage?
    private var language: AppLanguage { changedLanguage ?? preferredLanguage }
    @State private var dockError: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    illustration
                        .frame(maxWidth: .infinity, minHeight: 108)
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title).font(.system(size: 23, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                        Text(instruction).font(.body).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    options
                }
                .padding(.horizontal, 28).padding(.vertical, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack(spacing: 12) {
                Button(language("结束引导", "End tour"), action: onFinish)
                    .accessibilityIdentifier("DualDock.Onboarding.End")
                    .keyboardShortcut(.cancelAction)
                Text(String(format: language("第 %d 步，共 3 步", "Step %d of 3"), page + 1))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if page > 0 {
                    Button(language("上一步", "Back")) { page -= 1 }
                        .accessibilityIdentifier("DualDock.Onboarding.Back")
                }
                Button(page == 2 ? language("完成", "Done") : language("下一步", "Next")) {
                    if page == 2 { onFinish() } else { page += 1 }
                }
                .accessibilityIdentifier("DualDock.Onboarding.Next")
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 28).padding(.vertical, 13)
        }
        .environment(\.dualDockLanguage, language)
        .onReceive(NotificationCenter.default.publisher(for: .dualDockLanguageDidChange)) { _ in
            changedLanguage = .current
        }
    }

    private var title: String {
        switch page {
        case 0: return language("每块屏幕都有 Dock", "A Dock on every display")
        case 1: return language("整理应用，找到窗口", "Group apps and find a window")
        default: return language("双指切换到工具页", "Swipe to your tools")
        }
    }

    private var instruction: String {
        switch page {
        case 0:
            return language("将 DualDock 放在每块屏幕顺手的一侧。以后可随时从菜单栏的 DualDock 图标打开设置。",
                            "Give each display its own Dock position. You can always reach Settings from the DualDock menu bar icon.")
        case 1:
            return language("将一个图标拖到另一个图标中央，稍停再松开即可建组。点击分组展开，指向应用并点选缩略图即可切换窗口。",
                            "Hold one app icon over the center of another, then release to group them. Click the group to expand it. Hover over an app and click a thumbnail to switch windows.")
        default:
            return language("指针放在 Dock 上，用双指上下滑动切换应用和工具。Dock 在侧边时左右滑动。每块屏幕各自记住当前页。",
                            "With the pointer over the Dock, swipe up or down with two fingers to switch pages. Swipe left or right on a side Dock. Each display remembers its own page.")
        }
    }

    @ViewBuilder private var options: some View {
        switch page {
        case 0:
            SettingsGroup("") {
                SettingsOptionRow(language("屏幕与位置", "Displays & Position"),
                    detail: language("选择屏幕，再选择停靠边缘。尺寸可同步或逐屏设置。",
                                     "Choose a display and an edge. Sync sizes or adjust each display separately.")) {
                    Button(language("配置显示器…", "Set up displays…")) { openSettings(.displays) }
                        .accessibilityIdentifier("DualDock.Onboarding.displays")
                }
                Divider()
                SettingsSwitchRow(title: language("隐藏系统 Dock", "Hide the system Dock"),
                    detail: language("开启后，DualDock 运行期间会在所有屏幕上隐藏系统 Dock。关闭此项或正常退出即可恢复。",
                                     "Hide the system Dock on all displays while DualDock runs. Turn this off or quit normally to restore it."),
                    isOn: Binding(get: { store.configuration.hideSystemDock }, set: { hidden in
                        store.setSystemDockHidden(hidden)
                        dockError = store.configuration.hideSystemDock == hidden ? nil :
                            (store.notice?.text ?? language("无法更改系统 Dock 设置。", "Could not change the system Dock setting."))
                    }))
                    .disabled(!store.managesSystemDock)
                Text(language("也可在「系统设置 → 桌面与程序坞」开启「自动显示与隐藏程序坞」。",
                              "For macOS auto-hide, turn on “Automatically hide and show the Dock” in System Settings → Desktop & Dock."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let dockError { Text(dockError).font(.caption).foregroundStyle(.secondary) }
            }
        case 1:
            SettingsGroup("") {
                SettingsOptionRow(language("窗口权限", "Window permissions"),
                    detail: language("屏幕录制用于生成缩略图，辅助功能用于前置和关闭窗口。也可稍后授权。",
                                     "Screen Recording provides thumbnails. Accessibility lets you raise and close windows. You can grant access later.")) {
                    Button(language("查看权限…", "Review permissions…")) { openSettings(.permissions) }
                        .accessibilityIdentifier("DualDock.Onboarding.permissions")
                }
                Divider()
                SettingsOptionRow(language("固定常用应用", "Pin your favorite apps"),
                    detail: language("从访达拖入应用，或右键正在运行的应用，选择「固定到 DualDock」。",
                                     "Drag in an app from Finder, or right-click a running app and choose Pin to DualDock.")) {
                    Button(language("添加应用…", "Add apps…")) { openSettings(.apps) }
                        .accessibilityIdentifier("DualDock.Onboarding.apps")
                }
            }
        default:
            SettingsGroup("") {
                SettingsOptionRow(language("选择工具", "Choose tools"),
                    detail: language("点击「编辑」，从工具库拖入音乐、日历或 ToDo。调整顺序和宽度后点「确定」。",
                                     "Click Edit and drag Music, Calendar, or ToDo from the library. Arrange and resize your cards, then click Done.")) {
                    Button(language("配置工具页…", "Set up tools…")) { openSettings(.tools) }
                        .accessibilityIdentifier("DualDock.Onboarding.tools")
                }
                Divider()
                Text(language("想再看一次？打开「设置 → 支持 → 使用方法」重新运行引导。",
                              "To take this tour again, open Settings → Support → User Guide."))
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var illustration: some View {
        switch page {
        case 0:
            HStack(alignment: .bottom, spacing: 14) {
                sampleDisplay(width: 98, height: 61, sideDock: false)
                sampleDisplay(width: 132, height: 80, sideDock: true)
            }
        case 1:
            HStack(spacing: 12) {
                dockStrip {
                    sampleApps(size: 30, count: 2)
                }
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                Image(systemName: "folder.fill").font(.system(size: 56))
                    .foregroundStyle(Color.accentColor.gradient)
                    .overlay(alignment: .center) {
                        HStack(spacing: 0) { sampleApps(size: 19, count: 2) }.offset(y: 3)
                    }
            }
        default:
            HStack(spacing: 12) {
                dockStrip { sampleApps(size: 27, count: 3) }
                Image(systemName: "arrow.up.arrow.down").foregroundStyle(.secondary)
                dockStrip {
                    Image(systemName: "music.note").foregroundStyle(.pink)
                    Image(systemName: "calendar").foregroundStyle(.orange)
                    Image(systemName: "checklist").foregroundStyle(.blue)
                }.font(.title3)
            }
        }
    }

    private func sampleDisplay(width: CGFloat, height: CGFloat, sideDock: Bool) -> some View {
        VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.accentColor.opacity(0.09))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.secondary.opacity(0.55)) }
                .overlay(alignment: sideDock ? .trailing : .bottom) {
                    let layout = sideDock ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 3))
                    layout {
                        ForEach(0..<4) { _ in RoundedRectangle(cornerRadius: 1.6).fill(.tint).frame(width: 6, height: 6) }
                    }.padding(3).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4)).padding(4)
                }
                .frame(width: width, height: height)
            RoundedRectangle(cornerRadius: 1).fill(.secondary.opacity(0.55)).frame(width: 4, height: 4)
            Capsule().fill(.secondary.opacity(0.55)).frame(width: 25, height: 2)
        }
    }

    private func sampleApps(size: CGFloat, count: Int) -> some View {
        ForEach(SettingsDockExample.apps.prefix(count), id: \.id) { app in
            Image(nsImage: store.icon(for: app)).resizable().frame(width: size, height: size)
        }
    }

    private func dockStrip<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 5, content: content).padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.25), lineWidth: 0.5) }
    }
}
