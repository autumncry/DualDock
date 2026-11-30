import SwiftUI
import DualDockCore

struct LocalToolCardView: View {
    @Environment(\.dualDockLanguage) private var language
    let kind: ShelfLayout.Kind
    @ObservedObject var metrics: LocalToolMetrics
    let span: Int
    let horizontal: Bool
    let visible: Bool
    let onDetailChange: (Bool) -> Void
    @State private var detailOpen = false

    var body: some View {
        Button {
            if kind == .focusTimer { metrics.toggleFocus() } else { detailOpen = true }
        } label: {
            Group {
                if kind == .focusTimer, visible, metrics.focusEndsAt != nil {
                    TimelineView(.periodic(from: .now, by: 1)) { clock in face(at: clock.date) }
                } else {
                    face(at: .now)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(kind.name(in: language))
        .accessibilityValue(accessibleValue)
        .help(kind == .systemStatus ? language("查看 CPU、内存与交换空间", "View CPU, memory and swap usage") : kind.name(in: language))
        .toolCardPopover(isPresented: $detailOpen) { detail }
        .onChange(of: detailOpen) { _, value in onDetailChange(value) }
        .onDisappear { onDetailChange(false) }
        .contextMenu {
            Button(language("查看详情", "Show Details")) { detailOpen = true }
        }
    }

    private func face(at date: Date) -> LocalMetricFace {
        LocalMetricFace(kind: kind, metrics: metrics, span: span, horizontal: horizontal, date: date)
    }

    private var accessibleValue: String {
        switch kind {
        case .battery:
            return metrics.batteryState.description(in: language)
        case .storage:
            return metrics.diskAvailableBytes.map { formatStorage($0, language) } ?? "—"
        case .focusTimer:
            return countdown(metrics.focusEndsAt?.timeIntervalSinceNow ?? metrics.focusRemaining)
        case .systemStatus:
            return metrics.cpuPercent.map { formatPercent($0 / 100, language) } ?? "—"
        default: return ""
        }
    }

    @ViewBuilder private var detail: some View {
        switch kind {
        case .systemStatus:
            SystemStatusDetail(cpu: metrics.cpuPercent, resources: metrics.systemResources)
        case .battery:
            BatteryStatusDetail(state: metrics.batteryState)
        case .storage:
            StorageStatusDetail(free: metrics.diskAvailableBytes, total: metrics.diskTotalBytes)
        case .focusTimer:
            FocusTimerDetail(metrics: metrics)
        default:
            EmptyView()
        }
    }
}

private func formatPercent(_ fraction: Double, _ language: AppLanguage) -> String {
    fraction.formatted(.percent.precision(.fractionLength(0)).locale(Locale(identifier: language.rawValue)))
}

private func formatStorage(_ bytes: Int64, _ language: AppLanguage) -> String {
    ByteCountFormatStyle(style: .file, spellsOutZero: false)
        .locale(Locale(identifier: language.rawValue))
        .format(bytes)
}

private func countdown(_ interval: TimeInterval) -> String {
    let seconds = max(0, Int(ceil(interval)))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}

private struct ToolFaceReading: View {
    let reading: String
    let caption: String
    let compact: Bool
    let horizontal: Bool

    var body: some View {
        VStack(alignment: horizontal && !compact ? .leading : .center, spacing: 1) {
            Text(reading)
                .font(compact ? ToolCardStyle.compactValue : ToolCardStyle.faceValue)
                .lineLimit(1).minimumScaleFactor(0.85)
            if !compact {
                ViewThatFits(in: .horizontal) {
                    Text(caption).font(ToolCardStyle.faceCaption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                    Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
                }
            }
        }
    }
}

/// Read-only face used in both the Dock and its settings canvas.
struct LocalMetricFace: View {
    @Environment(\.dualDockLanguage) private var language
    let kind: ShelfLayout.Kind
    @ObservedObject var metrics: LocalToolMetrics
    let span: Int
    let horizontal: Bool
    var date: Date = .now

    var body: some View {
        ViewThatFits(in: .vertical) {
            if kind == .systemStatus { SystemStatusFace(metrics: metrics, span: span, horizontal: horizontal) }
            else { valueFace }
            // A very thin manually sized shelf still has room for the reading.
            Text(reading).font(ToolCardStyle.compactValue)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    private var valueFace: some View {
        let compact = span == 1
        let axis = horizontal && !compact ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 2))
        return axis {
            if kind == .battery {
                ToolBatteryGauge(state: metrics.batteryState, compact: true)
                    .frame(width: compact ? 21 : 24, height: compact ? 11 : 13)
            } else {
                Image(systemName: kind.symbol)
                    .font(.system(size: compact ? ToolCardStyle.compactSymbolSize : ToolCardStyle.symbolSize, weight: .medium))
                    .foregroundStyle(kind == .focusTimer ? Color.accentColor : .teal)
                    .accessibilityHidden(true)
            }
            ToolFaceReading(reading: reading, caption: caption, compact: compact, horizontal: horizontal)
        }
        .accessibilityElement(children: .combine)
    }

    private var reading: String {
        switch kind {
        case .systemStatus: return metrics.cpuPercent.map { formatPercent($0 / 100, language) } ?? "—"
        case .battery: return metrics.batteryPercent.map { formatPercent($0 / 100, language) } ?? "—"
        case .storage: return metrics.diskAvailableBytes.map { formatStorage($0, language) } ?? "—"
        case .focusTimer: return countdown(metrics.focusEndsAt?.timeIntervalSince(date) ?? metrics.focusRemaining)
        default: return ""
        }
    }

    private var caption: String {
        switch kind {
        case .battery:
            if case .reading(let reading) = metrics.batteryState, let status = reading.status(in: language) { return status }
            return language("电池", "Battery")
        case .storage: return language("可用空间", "Available")
        case .focusTimer: return metrics.focusEndsAt != nil ? language("专注中", "Focusing") : language("专注计时", "Focus timer")
        default: return ""
        }
    }
}

struct SystemStatusFace: View {
    @Environment(\.dualDockLanguage) private var language
    @ObservedObject var metrics: LocalToolMetrics
    let span: Int
    let horizontal: Bool

    var body: some View {
        let axis = horizontal && span > 1 ? AnyLayout(HStackLayout(spacing: 5)) : AnyLayout(VStackLayout(spacing: 1))
        let cpu = metrics.cpuPercent.map { formatPercent($0 / 100, language) } ?? "—"
        axis {
            Image(systemName: ShelfLayout.Kind.systemStatus.symbol)
                .font(.system(size: span == 1 ? ToolCardStyle.compactSymbolSize : ToolCardStyle.symbolSize, weight: .medium))
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                if horizontal && span >= 3 {
                    if span == 4 {
                        HStack(spacing: 7) {
                            faceValue(cpu, "CPU")
                            faceValue(percent(metrics.systemResources?.memory), language("内存", "RAM"))
                            faceValue(percent(metrics.systemResources?.swap), "Swap")
                        }.fixedSize(horizontal: true, vertical: false)
                    }
                    HStack(spacing: 7) {
                        faceValue(cpu, "CPU")
                        faceValue(percent(metrics.systemResources?.memory), language("内存", "RAM"))
                    }.fixedSize(horizontal: true, vertical: false)
                }
                faceValue(cpu, language("CPU 使用率", "CPU usage"))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func faceValue(_ reading: String, _ caption: String) -> some View {
        ToolFaceReading(reading: reading, caption: caption, compact: span == 1, horizontal: horizontal)
    }

    private func percent(_ usage: SystemByteUsage?) -> String {
        guard let usage, usage.total > 0 else { return "—" }
        return formatPercent(Double(usage.used) / Double(usage.total), language)
    }
}

struct SystemStatusDetail: View {
    @Environment(\.dualDockLanguage) private var language
    let cpu: Double?
    let resources: SystemResourceSnapshot?

    var body: some View {
        ToolCardPanel {
            ToolCardHeading(language("系统状态", "System Status"), symbol: "waveform.path.ecg", tint: .green)
            metricRow(language("CPU 使用率", "CPU usage"),
                      value: cpu.map { formatPercent($0 / 100, language) } ?? language("采样中…", "Sampling…"),
                      fraction: cpu.map { $0 / 100 })
            usageRow(language("已用内存", "Memory used"), usage: resources?.memory)
                .help(language("包含驻留的匿名内存、系统常驻内存和压缩内容实际占用的内存。", "Includes resident anonymous memory, wired memory and the physical size of compressed data."))
            usageRow(language("已用交换空间", "Swap used"), usage: resources?.swap)
                .help(language("当前交换用量与 macOS 已分配的交换空间。", "Current swap usage and the swap space allocated by macOS."))
        }
        .accessibilityIdentifier("DualDock.SystemStatus.Detail")
    }

    private func usageRow(_ title: String, usage: SystemByteUsage?) -> some View {
        let value: String
        if let usage, usage.total > 0 {
            let format = ByteCountFormatStyle(style: .memory, spellsOutZero: false)
                .locale(Locale(identifier: language.rawValue))
            value = format.format(Int64(usage.used)) + " / " + format.format(Int64(usage.total))
        } else if usage != nil {
            value = language("尚未分配", "Not allocated")
        } else {
            value = resources == nil ? language("读取中…", "Loading…") : language("暂不可用", "Unavailable")
        }
        let fraction = usage.flatMap { $0.total > 0 ? Double($0.used) / Double($0.total) : nil }
        return metricRow(title, value: value, fraction: fraction)
    }

    private func metricRow(_ title: String, value: String, fraction: Double?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.system(size: 12))
                Spacer(minLength: 4)
                Text(value).font(.system(size: 12, weight: .semibold)).monospacedDigit()
            }
            // Always reserve the track so the panel cannot jump as readings arrive.
            if let fraction { ToolCardMeter(fraction: fraction, tint: .accentColor) }
            else { Color.clear.frame(height: 5).accessibilityHidden(true) }
        }
        .accessibilityElement(children: .combine)
    }
}

private extension ToolBatteryReading {
    func status(in language: AppLanguage) -> String? {
        if fullyCharged { return language("已充满", "Fully charged") }
        if charging { return language("正在充电", "Charging") }
        switch powerSource {
        case .battery: return language("电池供电", "Using battery power")
        case .external: return language("外接电源", "External power")
        case .unknown: return nil
        }
    }
}

private extension ToolBatteryState {
    func description(in language: AppLanguage) -> String {
        switch self {
        case .loading: return language("正在读取电量…", "Reading battery…")
        case .unavailable: return language("暂时无法读取电池", "Battery information unavailable")
        case .notInstalled: return language("未检测到内置电池", "No built-in battery")
        case .reading(let value):
            return [formatPercent(value.percent / 100, language), value.status(in: language)].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

struct ToolBatteryGauge: View {
    let state: ToolBatteryState
    let compact: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Canvas { context, size in
            let bodyWidth = size.width * 0.92
            let stroke = max(compact ? 1.15 : 1.8, size.height * 0.065)
            let rect = CGRect(x: stroke / 2, y: stroke / 2, width: bodyWidth - stroke, height: size.height - stroke)
            let radius = size.height * 0.23
            let outline = Path(roundedRect: rect, cornerRadius: radius)
            let border = Color.primary.opacity(contrast == .increased ? 0.85 : 0.52)
            context.stroke(outline, with: .color(border), lineWidth: stroke)
            let cap = CGRect(x: bodyWidth + stroke / 2, y: size.height * 0.31,
                             width: size.width - bodyWidth - stroke, height: size.height * 0.38)
            context.fill(Path(roundedRect: cap, cornerRadius: cap.width / 2), with: .color(border))

            if let reading = state.reading {
                let inset = stroke + max(1, size.height * 0.075)
                let inner = CGRect(x: inset, y: inset, width: bodyWidth - 2 * inset, height: size.height - 2 * inset)
                let shape = Path(roundedRect: inner, cornerRadius: max(1, radius - inset / 2))
                let fraction = min(1, max(0, reading.percent / 100))
                var fillContext = context
                fillContext.clip(to: shape)
                let fill = CGRect(x: inner.minX, y: inner.minY, width: inner.width * fraction, height: inner.height)
                let color: Color = !reading.charging && reading.percent <= 20 ? .orange : .green
                fillContext.fill(Path(fill), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}

struct BatteryStatusDetail: View {
    @Environment(\.dualDockLanguage) private var language
    let state: ToolBatteryState

    var body: some View {
        ToolCardPanel(spacing: 14) {
            ToolCardHeading(language("电池", "Battery"), symbol: "bolt.circle", tint: .green)
            HStack(spacing: 12) {
                if let value = state.reading {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(formatPercent(value.percent / 100, language))
                            .font(ToolCardStyle.value)
                        if let status = value.status(in: language) {
                            HStack(spacing: 3) {
                                if value.charging { Image(systemName: "bolt.fill").accessibilityHidden(true) }
                                Text(status)
                            }.font(ToolCardStyle.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text(state.description(in: language))
                        .font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                ToolBatteryGauge(state: state, compact: false)
                    .frame(width: 70, height: 32)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("DualDock.Battery.Detail")
    }
}

struct StorageStatusDetail: View {
    @Environment(\.dualDockLanguage) private var language
    let free: Int64?
    let total: Int64?

    var body: some View {
        ToolCardPanel {
            ToolCardHeading(language("磁盘空间", "Disk Space"), symbol: "internaldrive", tint: .teal)
            VStack(alignment: .leading, spacing: 3) {
                Text(free.map { formatStorage($0, language) } ?? "—").font(ToolCardStyle.value)
                Text(language("可用空间", "Available space")).font(ToolCardStyle.caption).foregroundStyle(.secondary)
            }
            if let total, total > 0 {
                if let free { ToolCardMeter(fraction: Double(free) / Double(total), tint: .teal) }
                LabeledContent(language("总容量", "Total capacity"), value: formatStorage(total, language))
                    .font(ToolCardStyle.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("DualDock.Storage.Detail")
    }
}

private struct FocusTimerDetail: View {
    @Environment(\.dualDockLanguage) private var language
    @ObservedObject var metrics: LocalToolMetrics

    var body: some View {
        ToolCardPanel {
            ToolCardHeading(language("专注计时", "Focus Timer"), symbol: "timer", tint: .accentColor)
            if let end = metrics.focusEndsAt {
                TimelineView(.periodic(from: .now, by: 1)) { clock in
                    Text(countdown(end.timeIntervalSince(clock.date))).font(ToolCardStyle.value)
                }
            } else {
                Text(countdown(metrics.focusRemaining)).font(ToolCardStyle.value)
            }
            Picker(language("时长", "Duration"), selection: Binding(
                get: { Int(metrics.focusDuration / 60) },
                set: { metrics.setFocusDuration(minutes: $0) })) {
                    ForEach([5, 15, 25, 45, 60], id: \.self) { n in Text(language("\(n) 分钟", "\(n) minutes")).tag(n) }
                }
                .disabled(metrics.focusEndsAt != nil)
                .controlSize(.small)
            HStack {
                Button(metrics.focusEndsAt == nil ? language("开始或继续", "Start or Resume") : language("暂停", "Pause")) {
                    metrics.toggleFocus()
                }
                Button(language("重置", "Reset")) { metrics.resetFocus() }
            }
            .controlSize(.small)
        }
    }
}
