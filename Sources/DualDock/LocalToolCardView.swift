import SwiftUI
import DualDockCore

struct LocalToolCardView: View {
    @Environment(\.dualDockLanguage) private var language
    let kind: ShelfLayout.Kind
    @ObservedObject var metrics: LocalToolMetrics
    let span: Int
    let horizontal: Bool
    let visible: Bool
    var displayID: String? = nil
    let onDetailChange: (Bool) -> Void
    @State private var detailOpen = false

    var body: some View {
        Button {
            if kind != .focusTimer || !metrics.focusReminderPending { detailOpen = true }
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
        .accessibilityIdentifier("DualDock.Tool." + kind.rawValue)
        .accessibilityLabel(kind.name(in: language))
        .accessibilityValue(accessibleValue)
        .help(kind == .systemStatus ? language("查看 CPU、内存与交换空间", "View CPU, memory and swap usage") : kind.name(in: language))
        .toolCardPopover(isPresented: $detailOpen, anchorID: kind == .focusTimer ? .focusTimerAnchor : nil) { detail }
        .onChange(of: metrics.focusReminderPending) { _, pending in
            if kind == .focusTimer && pending { detailOpen = false }
        }
        .onChange(of: detailOpen) { _, value in onDetailChange(value) }
        .onDisappear { onDetailChange(false) }
        .contextMenu {
            Button(language("查看详情", "Show Details")) { detailOpen = true }
                .disabled(kind == .focusTimer && metrics.focusReminderPending)
        }
    }

    private func face(at date: Date) -> LocalMetricFace {
        LocalMetricFace(kind: kind, metrics: metrics, span: span, horizontal: horizontal, date: date, visible: visible)
    }

    private var accessibleValue: String {
        switch kind {
        case .battery:
            return metrics.batteryState.description(in: language)
        case .storage:
            return availableStorage(metrics.diskAvailableBytes.map { formatStorage($0, language) } ?? "—", language)
        case .focusTimer:
            return countdown(metrics.focusEndsAt?.timeIntervalSinceNow ?? metrics.focusRemaining)
        case .systemStatus:
            let cpu = metrics.cpuPercent.map { formatPercent($0 / 100, language) } ?? "—"
            let memory = metrics.systemResources?.memory?.fraction.map { formatPercent($0, language) } ?? "—"
            return language("CPU " + cpu + "，内存 " + memory, "CPU " + cpu + ", RAM " + memory)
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
            StorageStatusDetail(free: metrics.diskAvailableBytes, total: metrics.diskTotalBytes) {
                detailOpen = false
                StorageCleanupWindow.shared.show(language)
            }
        case .focusTimer:
            FocusTimerDetail(metrics: metrics, displayID: displayID)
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

private func availableStorage(_ amount: String, _ language: AppLanguage) -> String {
    language("剩余 " + amount, amount + " free")
}

private extension LocalToolMetrics.FocusPhase {
    func label(in language: AppLanguage) -> String {
        switch self {
        case .ready: return language("专注计时", "Focus timer")
        case .running: return language("专注中", "Focusing")
        case .paused: return language("已暂停", "Paused")
        case .completed: return language("已完成", "Complete")
        }
    }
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
    var visible = true

    @ViewBuilder var body: some View {
        if kind == .storage {
            StorageShelfFace(free: metrics.diskAvailableBytes, span: span, horizontal: horizontal)
        } else if kind == .systemStatus {
            if visible {
                let tick = floor(date.timeIntervalSinceReferenceDate / SystemShelfMetric.interval)
                let anchor = Date(timeIntervalSinceReferenceDate: tick * SystemShelfMetric.interval)
                TimelineView(.periodic(from: anchor, by: SystemShelfMetric.interval)) { clock in
                    systemFace(at: clock.date)
                }
            } else {
                systemFace(at: date)
            }
        } else {
            metricFace
        }
    }

    private func systemFace(at date: Date) -> some View {
        SystemStatusFace(metric: .at(date), cpu: metrics.cpuPercent, memory: metrics.systemResources?.memory,
                         span: span, horizontal: horizontal)
    }

    private var metricFace: some View {
        ViewThatFits(in: .vertical) {
            valueFace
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
        case .battery: return metrics.batteryPercent.map { formatPercent($0 / 100, language) } ?? "—"
        case .focusTimer: return countdown(metrics.focusEndsAt?.timeIntervalSince(date) ?? metrics.focusRemaining)
        default: return ""
        }
    }

    private var caption: String {
        switch kind {
        case .battery:
            if case .reading(let reading) = metrics.batteryState, let status = reading.status(in: language) { return status }
            return language("电池", "Battery")
        case .focusTimer: return metrics.focusPhase.label(in: language)
        default: return ""
        }
    }
}

enum SystemShelfMetric {
    case cpu, memory
    static let interval: TimeInterval = 5

    static func at(_ date: Date) -> Self {
        let slot = Int(floor(date.timeIntervalSinceReferenceDate / interval))
        return slot.isMultiple(of: 2) ? .cpu : .memory
    }
}

private extension SystemByteUsage {
    var fraction: Double? { total > 0 ? Double(used) / Double(total) : nil }
}

/// Resource cards share the same reading, caption and symbol at every width.
private struct ResourceShelfFace: View {
    let symbol: String
    let tint: Color
    let reading: String
    let compactReading: String
    let caption: String
    let shortCaption: String
    let span: Int
    let horizontal: Bool

    var body: some View {
        ViewThatFits {
            if horizontal && span > 1 {
                row(value: reading, title: caption)
                row(value: compactReading, title: caption, compact: true)
                row(value: compactReading, title: shortCaption, compact: true)
            }
            VStack(spacing: 1) {
                icon(size: ToolCardStyle.compactSymbolSize)
                Text(compactReading).font(ToolCardStyle.compactValue)
                Text(shortCaption).font(.system(size: 9)).foregroundStyle(.secondary)
            }.fixedSize()
            // Keep the identifying glyph even on a very thin, manually sized shelf.
            HStack(spacing: 2) {
                icon(size: 10)
                Text(compactReading).font(ToolCardStyle.compactValue).lineLimit(1).minimumScaleFactor(0.65)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(caption)
        .accessibilityValue(reading)
    }

    private func row(value: String, title: String, compact: Bool = false) -> some View {
        HStack(spacing: compact ? 3 : 5) {
            icon(size: compact ? ToolCardStyle.compactSymbolSize : ToolCardStyle.symbolSize)
            VStack(alignment: .leading, spacing: 1) {
                Text(value).font(ToolCardStyle.faceValue)
                Text(title).font(compact ? .system(size: 9) : ToolCardStyle.faceCaption).foregroundStyle(.secondary)
            }
        }.fixedSize()
    }

    private func icon(size: CGFloat) -> some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .medium)).foregroundStyle(tint)
            .accessibilityHidden(true)
    }
}

struct SystemStatusFace: View {
    @Environment(\.dualDockLanguage) private var language
    let metric: SystemShelfMetric
    let cpu: Double?
    let memory: SystemByteUsage?
    let span: Int
    let horizontal: Bool

    var body: some View {
        let isCPU = metric == .cpu
        let fraction = isCPU ? cpu.map { $0 / 100 } : memory?.fraction
        let reading = fraction.map { formatPercent($0, language) } ?? "—"
        ResourceShelfFace(symbol: isCPU ? "waveform.path.ecg" : "memorychip", tint: .green,
                          reading: reading, compactReading: reading,
                          caption: isCPU ? language("CPU 使用率", "CPU usage") : language("内存使用率", "RAM usage"),
                          shortCaption: isCPU ? "CPU" : language("内存", "RAM"),
                          span: span, horizontal: horizontal)
    }
}

struct SystemStatusDetail: View {
    @Environment(\.dualDockLanguage) private var language
    let cpu: Double?
    let resources: SystemResourceSnapshot?

    var body: some View {
        ToolCardPanel {
            ToolCardHeading(language("系统状态", "System Status"), symbol: "waveform.path.ecg", tint: .green)
            metricRow(language("CPU 使用率", "CPU usage"), fraction: cpu.map { $0 / 100 })
            metricRow(language("内存使用率", "RAM usage"), fraction: resources?.memory?.fraction)
            VStack(alignment: .leading, spacing: 7) {
                usageRow(language("通用内存", "Physical memory"), usage: resources?.memory)
                    .help(language("已用物理内存与总容量，包含驻留的匿名内存、系统常驻内存和压缩内容实际占用的内存。",
                                   "Used and total physical memory, including resident anonymous memory, wired memory and compressed data."))
                usageRow(language("交换内存（SWAP）", "Swap memory"), usage: resources?.swap)
                    .help(language("已用交换空间与 macOS 已分配的交换空间。", "Used swap and the swap space allocated by macOS."))
            }
            .padding(.leading, 12)
            .overlay(alignment: .leading) { Rectangle().fill(.separator).frame(width: 1) }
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
        return HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value).monospacedDigit()
        }
        .font(.system(size: 11))
        .accessibilityElement(children: .combine)
    }

    private func metricRow(_ title: String, fraction: Double?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.system(size: 12))
                Spacer(minLength: 4)
                Text(fraction.map { formatPercent($0, language) } ?? "—")
                    .font(.system(size: 12, weight: .semibold)).monospacedDigit()
            }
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

struct StorageShelfFace: View {
    @Environment(\.dualDockLanguage) private var language
    let free: Int64?
    let span: Int
    let horizontal: Bool

    var body: some View {
        let amount = free.map { formatStorage($0, language) } ?? "—"
        ResourceShelfFace(symbol: "internaldrive", tint: .teal, reading: amount, compactReading: compactAmount,
                          caption: language("磁盘剩余", "Free disk space"), shortCaption: language("磁盘剩余", span == 1 ? "Free" : "Disk free"),
                          span: span, horizontal: horizontal)
            .help(availableStorage(amount, language))
    }

    private var compactAmount: String {
        guard let free else { return "—" }
        let units: [(Int64, String)] = [(1_000_000_000_000, "TB"), (1_000_000_000, "GB"),
                                         (1_000_000, "MB"), (1_000, "KB")]
        guard let (scale, suffix) = units.first(where: { free >= $0.0 }) else { return "\(free) B" }
        let value = (Double(free) / Double(scale)).formatted(.number.precision(.fractionLength(0)))
        return value + " " + suffix
    }
}

struct StorageStatusDetail: View {
    @Environment(\.dualDockLanguage) private var language
    let free: Int64?
    let total: Int64?
    var onCleanup: () -> Void = { StorageCleanupWindow.shared.show(.current) }

    var body: some View {
        ToolCardPanel {
            ToolCardHeading(language("磁盘空间", "Disk Space"), symbol: "internaldrive", tint: .teal)
            Text(availableStorage(free.map { formatStorage($0, language) } ?? "—", language))
                .font(ToolCardStyle.value).lineLimit(1).minimumScaleFactor(0.75)
            if let total, total > 0 {
                if let free { ToolCardMeter(fraction: Double(free) / Double(total), tint: .teal) }
                LabeledContent(language("总容量", "Total capacity"), value: formatStorage(total, language))
                    .font(ToolCardStyle.caption).foregroundStyle(.secondary)
            }
            Divider()
            Button(language("清理旧文件…", "Clean Up Old Files…"), action: onCleanup)
                .controlSize(.small)
                .accessibilityIdentifier("DualDock.Storage.Cleanup")
        }
        .accessibilityIdentifier("DualDock.Storage.Detail")
    }
}

struct FocusTimerDetail: View {
    private static let presets = [5, 10, 20, 25, 45]
    @Environment(\.dualDockLanguage) private var language
    @ObservedObject var metrics: LocalToolMetrics
    let displayID: String?
    @State private var minutesText: String

    init(metrics: LocalToolMetrics, displayID: String? = nil) {
        self.metrics = metrics
        self.displayID = displayID
        _minutesText = State(initialValue: String(Int(metrics.focusDuration / 60)))
    }

    private var validMinutes: Int? {
        guard let minutes = Int(minutesText), LocalToolMetrics.focusMinuteRange.contains(minutes) else { return nil }
        return minutes
    }

    private var primaryActionTitle: String {
        switch metrics.focusPhase {
        case .ready: return language("开始", "Start")
        case .running: return language("暂停", "Pause")
        case .paused: return language("继续", "Resume")
        case .completed: return language("重新开始", "Start again")
        }
    }

    var body: some View {
        ToolCardPanel {
            ToolCardHeading(language("专注计时", "Focus Timer"), symbol: "timer", tint: .accentColor) {
                if metrics.focusPhase != .ready {
                    Text(metrics.focusPhase.label(in: language)).font(ToolCardStyle.caption).foregroundStyle(.secondary)
                }
            }
            TimelineView(.animation(minimumInterval: 1, paused: metrics.focusEndsAt == nil)) { clock in
                countdownRow(remaining: metrics.focusEndsAt?.timeIntervalSince(clock.date) ?? metrics.focusRemaining)
            }
            presetsRow
            customDurationRow

            HStack {
                Button(primaryActionTitle) { metrics.toggleFocus(on: displayID) }
                    .buttonStyle(.borderedProminent)
                    .disabled(metrics.canSetFocusDuration && validMinutes == nil)
                    .accessibilityIdentifier("DualDock.Focus.Toggle")
                Button(language("结束", "End")) { metrics.endFocus() }
                    .disabled(metrics.focusPhase == .ready)
                    .accessibilityIdentifier("DualDock.Focus.End")
            }
        }
        .controlSize(.small)
        .onChange(of: metrics.focusDuration) { _, duration in
            let value = Int(duration / 60)
            if validMinutes != value { minutesText = String(value) }
        }
        .onChange(of: metrics.canSetFocusDuration) { _, editable in
            if !editable { minutesText = String(Int(metrics.focusDuration / 60)) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("DualDock.Focus.Detail")
    }

    private func countdownRow(remaining: TimeInterval) -> some View {
        HStack(spacing: 6) {
            Text(countdown(remaining)).font(ToolCardStyle.value).lineLimit(1)
            Spacer(minLength: 4)
            adjustmentButton(minutes: -5)
            adjustmentButton(minutes: 5)
        }
    }

    private func adjustmentButton(minutes: Int) -> some View {
        let subtract = minutes < 0
        let label = subtract ? language("减少 5 分钟", "Subtract 5 minutes") : language("增加 5 分钟", "Add 5 minutes")
        return Button {
            metrics.adjustFocus(byMinutes: minutes)
            minutesText = String(Int(metrics.focusDuration / 60))
        } label: {
            Text(subtract ? language("−5 分", "−5 min") : language("+5 分", "+5 min"))
                .monospacedDigit()
        }
        .disabled(!metrics.canAdjustFocus(byMinutes: minutes))
        .accessibilityLabel(label)
        .accessibilityIdentifier(subtract ? "DualDock.Focus.SubtractFive" : "DualDock.Focus.AddFive")
        .help(label)
    }

    private var presetsRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(language("常用时长（分钟）", "Presets (minutes)"))
                .font(ToolCardStyle.caption).foregroundStyle(.secondary)
            HStack(spacing: 5) {
                ForEach(Self.presets, id: \.self) { minutes in
                    let selected = metrics.canSetFocusDuration && validMinutes == minutes
                    Button {
                        setMinutes(minutes)
                    } label: {
                        HStack(spacing: 3) {
                            if selected {
                                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                            }
                            Text(verbatim: String(minutes)).monospacedDigit()
                        }
                        .frame(maxWidth: .infinity, minHeight: 18)
                    }
                    .buttonStyle(.bordered)
                    .tint(selected ? Color.accentColor : nil)
                    .accessibilityLabel(language("\(minutes) 分钟", "\(minutes) minutes"))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("DualDock.Focus.Preset.\(minutes)")
                }
            }
        }
        .disabled(!metrics.canSetFocusDuration)
    }

    private var customDurationRow: some View {
        HStack(spacing: 6) {
            Text(language("自定义时长", "Custom duration"))
            Spacer(minLength: 4)
            if validMinutes == nil {
                Text("1–180").font(ToolCardStyle.caption).foregroundStyle(.red)
            }
            TextField("1–180", text: Binding(get: { minutesText }, set: { input in
                minutesText = input
                if let value = Int(input) { metrics.setFocusDuration(minutes: value) }
            }))
            .frame(width: 45).multilineTextAlignment(.trailing)
            .accessibilityLabel(language("专注时长（分钟）", "Focus duration in minutes"))
            .accessibilityIdentifier("DualDock.Focus.Minutes")
            Text(language("分钟", "min")).foregroundStyle(.secondary)
            Stepper(language("调整分钟数", "Adjust minutes"), value: Binding(
                get: { Int(metrics.focusDuration / 60) }, set: setMinutes
            ), in: LocalToolMetrics.focusMinuteRange)
            .labelsHidden().accessibilityIdentifier("DualDock.Focus.Stepper")
        }
        .help(language("1–180 分钟", "1–180 minutes"))
        .disabled(!metrics.canSetFocusDuration)
    }

    private func setMinutes(_ minutes: Int) {
        minutesText = String(minutes)
        metrics.setFocusDuration(minutes: minutes)
    }
}
