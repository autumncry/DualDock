import SwiftUI
import AppKit

extension AIQuotaProvider {
    var symbol: String {
        switch self { case .codex: return "terminal"; case .claude: return "asterisk"; case .gemini: return "sparkles"; case .cursor: return "cursorarrow" }
    }
    var tint: Color {
        switch self { case .codex: return .blue; case .claude: return .orange; case .gemini: return .purple; case .cursor: return .primary }
    }

    func quotaTitle(in language: AppLanguage) -> String {
        if self == .gemini { return ShelfLayout.Kind.geminiQuota.name(in: language) }
        return language("\(name) 余量", "\(name) quota")
    }
}

/// Tick at the reset second within each minute, including the reset itself.
/// These ticks update text only; fetching is owned by the quota service.
private struct QuotaMinuteClock<Content: View>: View {
    let reset: Date?
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        let now = Date.now
        if let reset, reset > now {
            let minutes = ceil(reset.timeIntervalSince(now) / 60)
            let anchor = reset.addingTimeInterval(-minutes * 60)
            TimelineView(.periodic(from: anchor, by: 60)) { context in content(context.date) }
        } else {
            content(now)
        }
    }
}

/// A passive face shared with Settings. Rendering it never contacts a provider.
struct AIQuotaPreviewView: View {
    @Environment(\.dualDockLanguage) private var language
    let provider: AIQuotaProvider
    @ObservedObject var service: AIQuotaService
    let span: Int
    var horizontal: Bool = true

    private var status: String {
        if provider == .cursor && service.cursorSource == nil { return language("选择套餐", "Choose plan") }
        if service.isRefreshing(provider) { return language("查询中", "Loading") }
        if service.issues[provider] == .signIn { return language("待登录", "Sign in") }
        return service.issues[provider] == nil ? language("点击刷新", "Click to refresh") : language("暂不可用", "Unavailable")
    }

    var body: some View {
        let window = service.selected(provider)
        QuotaMinuteClock(reset: window?.reset) { now in
            if let window {
                readingFace(window, now: now)
            } else {
                ViewThatFits(in: .horizontal) {
                    if horizontal && span >= 2 {
                        HStack(spacing: 4) {
                            symbol
                            VStack(alignment: .leading, spacing: 1) {
                                Text(provider.name).font(ToolCardStyle.faceCaption)
                                Text(status).font(ToolCardStyle.faceValue)
                            }
                        }.fixedSize()
                    }
                    VStack(spacing: 2) {
                        symbol
                        Text(status).font(ToolCardStyle.compactValue).lineLimit(1).minimumScaleFactor(0.75)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(provider.quotaTitle(in: language))
                .accessibilityValue(status)
            }
        }
    }

    private var symbol: some View {
        Image(systemName: provider.symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(provider.tint)
    }

    private func readingFace(_ window: AIQuotaWindow, now: Date) -> some View {
        let countdown = window.reset.flatMap { QuotaResetCountdown(reset: $0, now: now) }
        let expired = window.reset.map { $0 <= now } ?? false
        let amount = expired ? language("待更新", "Due") : window.amount
        let resetDate = window.resetDescription.map { language("重置日期：" + $0, "Reset date: " + $0) }
        let noTime = expired ? language("已到重置时间", "Reset due") : (resetDate ?? language("重置时间未知", "Reset unknown"))
        let nextReset = countdown.map { language("下次重置：" + $0.compact, "Next reset: " + $0.compact) } ?? noTime
        let stale = service.isStale(provider)
        let alignment: HorizontalAlignment = horizontal && span >= 2 ? .leading : .center
        return VStack(alignment: alignment, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                if horizontal && span >= 3 {
                    amountRow(title: provider.name + " · " + window.title(in: language), amount: amount, stale: stale)
                }
                if horizontal && span >= 2 {
                    amountRow(title: provider.name, amount: amount, stale: stale)
                }
                amountRow(title: nil, amount: amount, stale: stale)
                HStack(spacing: 1) {
                    Image(systemName: provider.symbol).font(.system(size: 9, weight: .medium)).foregroundStyle(provider.tint)
                    Text(amount).font(ToolCardStyle.compactValue).lineLimit(1).minimumScaleFactor(0.72)
                }
            }
            ViewThatFits(in: .horizontal) {
                Text(nextReset).fixedSize()
                if let countdown {
                    ViewThatFits(in: .vertical) {
                        VStack(alignment: alignment, spacing: 0) {
                            Text(language("下次重置", "Next reset"))
                            Text(countdown.compact)
                        }.fixedSize()
                        Text(countdown.compact).fixedSize()
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    Text(countdown.compact).fixedSize()
                    Text(countdown.compact).fontWidth(.condensed).fixedSize()
                    Text(countdown.leadingUnit)
                } else {
                    Text(expired ? language("待刷新", "Refresh") : language("见详情", "Details"))
                }
            }
            .font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(provider.quotaTitle(in: language))
        .accessibilityValue([window.title(in: language), amount, nextReset,
                             stale ? language("上次读数", "Last reading") : nil].compactMap { $0 }.joined(separator: " · "))
        .help([provider.name, window.title(in: language), nextReset].joined(separator: " · "))
    }

    private func amountRow(title: String?, amount: String, stale: Bool) -> some View {
        HStack(spacing: 3) {
            symbol
            if let title { Text(title).font(ToolCardStyle.faceCaption) }
            Text(amount).font(ToolCardStyle.faceValue)
            if stale { Image(systemName: "clock").font(.system(size: 8)).foregroundStyle(.secondary) }
        }.fixedSize()
    }
}

struct AIQuotaCardView: View {
    let provider: AIQuotaProvider
    @ObservedObject var service: AIQuotaService
    let span: Int
    let horizontal: Bool
    var onDetailChange: (Bool) -> Void
    @State private var open = false
    @State private var detailID = UUID()
    var body: some View {
        Button {
            service.openCard(provider)
            open = true
        } label: {
            AIQuotaPreviewView(provider:provider,service:service,span:span,horizontal:horizontal)
                .frame(maxWidth:.infinity,maxHeight:.infinity).contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityIdentifier("DualDock.Quota.Card." + provider.rawValue)
        .help(provider == .gemini ? L("查看 Antigravity 的 Gemini 额度", "View Gemini quota from Antigravity")
                                  : L("查看 \(provider.name) 的剩余额度", "View remaining \(provider.name) quota"))
        .toolCardPopover(isPresented: $open) {
            AIQuotaDetail(provider:provider,service:service)
        }
        .onChange(of:open) { _, active in
            service.setDetail(active ? provider : nil,id:detailID)
            onDetailChange(active)
        }
        .onDisappear {
            service.setDetail(nil,id:detailID);onDetailChange(false)
        }
    }
}

struct AIQuotaDetail: View {
    @Environment(\.dualDockLanguage) private var language
    let provider: AIQuotaProvider
    @ObservedObject var service: AIQuotaService
    @State private var confirmingClaude = false

    var body: some View {
        ToolCardPanel(width: 313) {
            ToolCardHeading(provider.quotaTitle(in: language), symbol: provider.symbol, tint: provider.tint) {
                if provider != .cursor || service.cursorSource != nil {
                    if service.isRefreshing(provider) {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(language("正在查询额度", "Checking quota"))
                    }
                    Button {
                        service.refresh(provider)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(service.isRefreshing(provider))
                    .accessibilityLabel(language("刷新额度", "Refresh quota"))
                    .accessibilityIdentifier(provider == .gemini ? "DualDock.Quota.Antigravity.Refresh" : "DualDock.Quota." + provider.rawValue + ".Refresh")
                    .help(language("刷新额度", "Refresh quota"))
                }
            }
            if let reading = service.snapshots[provider], !reading.windows.isEmpty {
                let rows = VStack(alignment: .leading, spacing: 12) {
                    ForEach(reading.windows) { w in
                        QuotaMinuteClock(reset: w.reset) { now in
                            limitRow(w, now: now)
                        }
                    }
                }
                if reading.windows.count <= 3 {
                    rows.fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView { rows }.frame(height: 195)
                }
                Text((provider == .claude ? language("读取于 ", "Read at ") : language("更新于 ", "Updated ")) + formattedDate(reading.updated))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let issue = service.issues[provider], provider == .claude || (provider == .codex && issue != .signIn) {
                Text(issue.text).font(.callout).foregroundStyle(.secondary)
            }
            switch provider {
            case .codex:
                if service.issues[.codex] == .signIn {
                    Text(language("请在 Codex 中登录 ChatGPT 账号，再点刷新。", "Sign in to your ChatGPT account in Codex, then refresh."))
                        .font(ToolCardStyle.caption).foregroundStyle(.secondary)
                }
            case .claude:
                Text(service.claudeFromStatusLine ? L("上次状态行读数", "Last status-line reading")
                     : (service.snapshots[.claude]?.sourceIsCached == true
                        ? L("Claude Code 返回了上次记录的额度。", "Claude Code returned last-known usage.")
                        : L("从官方 Claude Code 的 /usage 读取；CLI 可能复用近期缓存。", "Read from Claude Code /usage. The CLI may reuse a recent reading.")))
                    .font(.caption).foregroundStyle(.secondary)
                if service.claudeToken != nil {
                    Text(L("已启用备用状态行。主动查询不可用时，可查看上次状态行读数。",
                           "Status-line fallback is enabled. Its last reading can be shown when an active query is unavailable."))
                        .font(.caption).foregroundStyle(.secondary)
                } else if confirmingClaude {
                    Text(L("连接后会保留你原有的状态行命令，并接替可验证的旧试用版回调。下次会话起只保存限额和重置时间。",
                           "Keep your existing status-line command and replace a verified preview callback. Only limits and reset times are saved, starting with the next session."))
                        .font(.callout)
                    HStack {
                        Button(L("允许接入","Allow Connection")) { service.connectClaude();confirmingClaude = false }
                        Button(L("取消","Cancel")) { confirmingClaude = false }
                    }
                } else { Button(L("启用备用状态行…","Connect Claude Code Status Line…")) { confirmingClaude = true } }
            case .cursor:
                CursorQuotaSourceView(service: service)
            case .gemini:
                AntigravityQuotaStatusView(service: service)
            }
            Divider()
            HStack {
                Text(language("自动刷新", "Auto-refresh"))
                Spacer()
                Picker(language("自动刷新", "Auto-refresh"), selection: Binding(
                    get: { service.refreshInterval(for: provider) },
                    set: { service.setRefreshInterval($0, for: provider) }
                )) {
                    Text(language("每小时", "Every hour")).tag(AIQuotaRefreshInterval.hourly)
                    Text(language("每 5 小时", "Every 5 hours")).tag(AIQuotaRefreshInterval.fiveHours)
                    Text(language("手动", "Manual")).tag(AIQuotaRefreshInterval.manual)
                }
                .pickerStyle(.menu).labelsHidden().fixedSize().controlSize(.small)
                .accessibilityIdentifier("DualDock.Quota." + provider.rawValue + ".Interval")
            }
            if service.isConnected(provider) {
                let action = provider == .gemini
                    ? language("清除 Antigravity 读数", "Clear Antigravity readings")
                    : language("断开连接并清除读数", "Disconnect and clear readings")
                Button(action) {
                    service.disconnect(provider)
                }
                    .buttonStyle(.link).font(.caption)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("DualDock.Quota.Detail." + provider.rawValue)
    }

    private func limitRow(_ window: AIQuotaWindow, now: Date) -> some View {
        let expired = window.reset.map { $0 <= now } ?? false
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(window.title(in: language))
                    Spacer()
                    Text(expired ? language("等待更新", "Awaiting update") : language("剩余 " + window.amount, window.amount + " left"))
                        .font(.system(size: 14, weight: .semibold)).monospacedDigit()
                }
                if let percent = window.remainingPercent, !expired {
                    ToolCardMeter(fraction: percent / 100, tint: percent <= 20 ? .orange : provider.tint)
                }
                if let reset = window.reset {
                    let time = QuotaResetCountdown.resetTime(reset, in: language)
                    Text(language("下次重置时间：" + time, "Next reset: " + time))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(QuotaResetCountdown(reset: reset, now: now)?.detail(in: language)
                         ?? language("已到重置时间，等待读数更新", "Reset due. Awaiting a new reading."))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else if let description = window.resetDescription {
                    Text(language("下次重置日期：" + description, "Next reset date: " + description))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(language("重置时间暂未提供", "Reset time unavailable"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button { service.pin(window.id, for: provider) } label: {
                Image(systemName: service.selected(provider)?.id == window.id ? "pin.fill" : "pin")
            }.buttonStyle(.plain)
                .accessibilityLabel(language("固定此窗口", "Pin this limit to the Dock"))
        }
    }

    private func formattedDate(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened,
                                        locale: Locale(identifier: language.rawValue)))
    }
}
