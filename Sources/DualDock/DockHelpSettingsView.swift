import SwiftUI

struct DockHelpSettingsView: View {
    @Environment(\.dualDockLanguage) private var localize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                NotificationCenter.default.post(name: .showDualDockOnboarding, object: nil)
            } label: {
                Label(localize("打开新手引导", "Open Getting Started"), systemImage: "book")
            }
            .accessibilityIdentifier("DualDock.Help.Onboarding")
            GroupBox {
                VStack(alignment: .leading, spacing: 0) {
                    guideRow(localize("工具页", "Tools page"), symbol: "rectangle.2.swap") {
                        Text(localize("在顶部或底部 Dock 上双指上下滑，在侧边 Dock 上左右滑。同向连续滑动可循环切换应用页和工具页，沿栏滑动可浏览本页更多项目。每块屏幕可以停在不同页。到“Dock → 工具页”添加卡片、调宽度或叠放卡片。", "Swipe up or down on a horizontal Dock, or left or right on a side Dock. Keep swiping in either direction to cycle between Apps and Tools. Scroll along the bar to see more items on the current page. Each display keeps its own page. Open Dock → Tools Page to add, resize, or stack cards."))
                    }
                    Divider()
                    guideRow(localize("整理应用", "Organize apps"), symbol: "folder") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(localize("从 Finder 拖入应用，也可在“通用”中添加。将图标拖到另一个图标中央，稍作停留再松开即可成组。右键点按活动应用可加入已有分组，右键点按分组可重命名或拆分。", "Drag apps from Finder or add them in General. Hold an icon over another and release to create a group. Right-click a running app to add it to an existing group, or right-click a group to rename or ungroup it."))
                            Text(localize("点击文件夹展开。点击组内应用后，指针停在文件夹、成员或窗口预览上时会保持展开。移开片刻后收起，再点文件夹也可立即收起。", "Click a folder to open it. After you click a member, the folder stays open while the pointer is over its icon, its members, or their previews. Move away briefly to close it, or click the folder again to close it immediately."))
                        }
                    }
                    Divider()
                    guideRow(localize("点击应用图标", "Clicking app icons"), symbol: "macwindow") {
                        Text(localize("点击图标可将选中的后台窗口带到前台。普通窗口已在前台时，点击可最小化，再点可还原。右键图标可选择窗口。最大化或全屏的窗口只前置。悬停可查看预览，可关闭的窗口会显示 ×，未保存内容由原应用确认。", "Click an app icon to bring the selected window forward. If it’s already in front, click to minimize it and click again to restore it. Right-click to choose a window. Clicking a maximized or full-screen window’s app icon only brings it forward. Hover to preview a window. The × closes supported windows with the app’s usual save confirmation."))
                    }
                    .help(localize("窗口动画跟随 macOS 和原应用。", "Window animations follow macOS and the app."))
                    Divider()
                    guideRow(localize("多屏与全屏", "Displays & full screen"), symbol: "display") {
                        Text(localize("每块屏幕可单独设定位置，尺寸可选择同步。镜像屏幕跟随源屏幕。开启“自动隐藏 Dock”后，指针在对应屏幕边缘停留可唤出，移开后收起。全屏时也可这样唤出 Dock。", "Set a position for each display and optionally sync their sizes. Mirrored displays follow their source. With auto-hide on or an app in full screen, pause at the Dock edge to reveal it and move away to hide it."))
                    }
                }.padding(.horizontal, 6)
            }
            SettingsGroup(localize("调整外观", "Adjust the Dock"), spacing: 8) {
                Text(localize("选择预设，再调大小、图标间距和长度。示例图标会随设置变化。", "Choose a preset, then adjust size, spacing, and length. The sample icons follow these settings."))
                DisclosureGroup(localize("大小与高级设置有什么区别？", "How do sizing controls work?")) {
                    Text(localize("大小控制图标，栏高默认自动计算。0% 间距使可见图标边缘贴合，100% 留出约一个图标宽度。展开“高级设置”可调整留白、栏高与溢出行为。", "Size controls the icons and the Dock normally grows to fit them. At 0% spacing the visible edges touch. At 100% the gap is about one icon wide. Open Advanced for padding, Dock height, and overflow."))
                        .foregroundStyle(.secondary).padding(.top, 4)
                }
                DisclosureGroup(localize("如何直接拖动 Dock？", "How do I resize the Dock directly?")) {
                    Text(localize("拖内侧边调整高度，图标保留比例。拖两端调整长度，贴合内容时，两端拖动设定留白。拖内侧角落等比缩放，拖动方向随 Dock 位置旋转。", "Drag the inner edge to change height or either end to change length. In Fit mode, dragging an end sets the padding. Drag an inner corner to scale both axes. Icons keep their proportions and the handles follow the Dock position."))
                        .foregroundStyle(.secondary).padding(.top, 4)
                }
            }
            Text(localize("右键 Dock 空白处或点击菜单栏的 DualDock 图标即可打开设置。", "Open Settings from the menu bar icon or by right-clicking an empty area of the Dock."))
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func guideRow<Content: View>(_ title: String, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Label {
                Text(title).font(.system(size: 13, weight: .medium))
            } icon: {
                Image(systemName: symbol).foregroundStyle(.secondary)
            }.frame(width: 128, alignment: .leading)
            content().font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 9)
    }
}
