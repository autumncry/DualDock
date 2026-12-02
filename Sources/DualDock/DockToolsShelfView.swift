import AppKit
import SwiftUI
import DualDockCore

struct DockToolsShelfView: View {
    @ObservedObject var store: DockToolsStore
    let displayID: String
    let edge: DockEdge
    let iconSize: CGFloat
    @State private var language = AppLanguage.current

    var body: some View {
        GeometryReader { proxy in
            let horizontal = edge.isHorizontal
            let cross = max(1, horizontal ? proxy.size.height : proxy.size.width)
            let main = max(1, horizontal ? proxy.size.width : proxy.size.height)
            let unit = max(30, min(max(1, iconSize), cross - 4))
            if store.layout.slots.isEmpty {
                Button(action: DockToolsStore.openSettings) {
                    Label(language("添加工具", "Add Tools"), systemImage: "plus")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let flow = horizontal ? AnyLayout(HStackLayout(spacing: 5)) : AnyLayout(VStackLayout(spacing: 5))
                ScrollView(horizontal ? .horizontal : .vertical) {
                    flow {
                        ForEach(store.layout.slots) { slot in
                            let length = unit * CGFloat(slot.span) + CGFloat(slot.span - 1) * 5
                            if let card = store.selectedCard(in: slot, on: displayID) {
                                DockToolTile(store: store, data: store.data, slot: slot, card: card,
                                             displayID: displayID, horizontal: horizontal,
                                             width: horizontal ? length : max(1, cross - 4),
                                             height: horizontal ? max(1, cross - 4) : length)
                                .id(card.id)
                            }
                        }
                    }
                    .padding(horizontal ? .horizontal : .vertical, 4)
                    .frame(minWidth: horizontal ? main : nil, minHeight: horizontal ? nil : main)
                    .frame(width: horizontal ? nil : cross, height: horizontal ? cross : nil)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: horizontal ? .horizontal : .vertical)
            }
        }
        .environment(\.toolShelfEdge, edge)
        .environment(\.dualDockLanguage, language)
        .environment(\.locale, Locale(identifier: language.rawValue))
        .onReceive(NotificationCenter.default.publisher(for: .dualDockLanguageDidChange)) { _ in language = .current }
        .accessibilityIdentifier("DualDock.ToolsShelf")
    }
}

private struct DockToolTile: View {
    @Environment(\.dualDockLanguage) private var localize
    @ObservedObject var store: DockToolsStore
    let data: ToolDataService
    let slot: ShelfLayout.Slot
    let card: ShelfLayout.Card
    let displayID: String
    let horizontal: Bool
    let width: CGFloat
    let height: CGFloat
    @State private var showDetail = false
    @State private var actionFailed = false

    var body: some View {
        let rowLayout = horizontal ? AnyLayout(HStackLayout(spacing: 2)) : AnyLayout(VStackLayout(spacing: 2))
        rowLayout {
            if let provider = card.kind.quotaProvider {
                AIQuotaCardView(provider: provider, service: store.quota, span: slot.span, horizontal: horizontal) { open in
                    store.setDetailOpen(open, cardID: card.id, on: displayID)
                }
            } else if card.kind == .todo {
                TodoToolCardView(store: store.todos) { open in
                    store.setDetailOpen(open, cardID: card.id, on: displayID)
                }
            } else if card.kind.isLocalMetric {
                LocalToolCardView(kind: card.kind, metrics: store.metrics, span: slot.span,
                                  horizontal: horizontal, visible: store.visibleDisplays.contains(displayID),
                                  displayID: displayID) { open in
                    store.setDetailOpen(open, cardID: card.id, on: displayID)
                }
            } else if card.kind == .music {
                Button { showDetail = true } label: {
                    MusicShelfFace(data: data, compact: slot.span == 1, horizontal: horizontal)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(localize("显示音乐播放器", "Show Music Player"))
                .accessibilityIdentifier("DualDock.Music.OpenPlayer")
                .help(localize("显示正在播放的音乐", "Show Now Playing"))
                .toolCardPopover(isPresented: $showDetail) { MusicPlayerView(data: data) }
            } else {
                Button(action: primaryAction) {
                    StandardToolFace(card: card, data: data, cityName: store.city?.name,
                                     span: slot.span, horizontal: horizontal)
                }
                .buttonStyle(.plain)
                    .toolCardPopover(isPresented: $showDetail) {
                        if card.kind == .calendar { ToolCalendarView(data: data, todos: store.todos) }
                        else { detail }
                    }
            }
            if slot.cards.count > 1 {
                let index = (slot.cards.firstIndex(of: card) ?? 0) + 1
                iconButton(symbol: horizontal ? "chevron.right" : "chevron.down",
                           label: localize("下一张卡片", "Next Card") + " (\(index)/\(slot.cards.count))") {
                    store.advance(slot, on: displayID)
                }
            }
        }
        .padding(.horizontal, width > 48 ? 5 : 2)
        .padding(.vertical, 2)
        .frame(width: width, height: height)
        .toolShelfTileSurface(radius: min(11, min(width, height) / 3))
        .onChange(of: showDetail) { _, isOpen in store.setDetailOpen(isOpen, cardID: card.id, on: displayID) }
        .onDisappear { store.setDetailOpen(false, cardID: card.id, on: displayID) }
        .contextMenu {
            Button(localize("工具页设置…", "Tools Page Settings…"), action: DockToolsStore.openSettings)
            if slot.cards.count > 1 {
                Divider()
                ForEach(Array(slot.cards.enumerated()), id: \.element.id) { index, entry in
                    Button(entry.title) {
                        let current = slot.cards.firstIndex(of: card) ?? 0
                        store.advance(slot, on: displayID, by: index - current)
                    }
                }
            }
        }
    }

    private func iconButton(symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
                .frame(width: horizontal ? min(20, width * 0.30) : max(12, width - 8),
                       height: horizontal ? min(34, max(14, height - 4)) : min(19, height * 0.23))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label).help(label)
    }

    private func primaryAction() {
        actionFailed = false
        switch card.kind {
        case .weather:
            if store.city == nil { store.requestCityEditor() } else { showDetail = true }
        case .calendar: showDetail = true
        case .launcher:
            guard let d = card.destination, DockToolsStore.open(d) else {
                actionFailed = true
                showDetail = true
                return
            }
        default: break
        }
    }

    @ViewBuilder private var detail: some View {
        if actionFailed {
            ToolCardPanel {
                ToolCardHeading(card.title, symbol: card.symbol, tint: .accentColor)
                Text(localize("无法打开这个项目。请在工具页设置中检查目标。", "Check this item’s target in Tools Page Settings."))
                    .foregroundStyle(.secondary)
                Button(localize("工具页设置…", "Tools Page Settings…"), action: DockToolsStore.openSettings)
            }
        } else if card.kind == .weather {
            WeatherToolDetail(data: data, cityName: store.city?.name, editCity: store.requestCityEditor)
        }
    }
}

@MainActor
enum DockToolArtwork {
    static let cache = NSCache<NSString, NSImage>()
    static func icon(at url: URL) -> NSImage {
        let key = url.path as NSString
        if let image = cache.object(forKey: key) { return image }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        cache.setObject(image, forKey: key)
        return image
    }
}
