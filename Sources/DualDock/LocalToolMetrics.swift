import Combine
import Darwin
import Foundation
import IOKit.ps

/// All displays share one sampler. These values come from this Mac.
@MainActor
final class LocalToolMetrics: ObservableObject {
    private struct Readings: Equatable {
        var cpuPercent: Double?
        var system: SystemResourceSnapshot?
        var battery: ToolBatteryState = .loading
        var diskAvailableBytes: Int64?
        var diskTotalBytes: Int64?
    }

    // Publish the completed sample in one transaction so cards and open panels
    // never lay out an intermediate combination of CPU, memory, and battery data.
    @Published private var readings = Readings()
    var cpuPercent: Double? { readings.cpuPercent }
    var systemResources: SystemResourceSnapshot? { readings.system }
    var batteryState: ToolBatteryState { readings.battery }
    var batteryPercent: Double? { readings.battery.reading?.percent }
    var diskAvailableBytes: Int64? { readings.diskAvailableBytes }
    var diskTotalBytes: Int64? { readings.diskTotalBytes }
    enum FocusPhase { case ready, running, paused, completed }
    static let focusMinuteRange = 1...180
    private static let maxFocusSeconds = TimeInterval(focusMinuteRange.upperBound * 60)

    @Published private var timer: SavedTimer
    var focusReminderPending: Bool { timer.reminderPending == true }
    var focusDisplayID: String? { timer.displayID }
    var focusReminderPublisher: AnyPublisher<Bool, Never> {
        $timer.map { $0.reminderPending == true }.removeDuplicates().eraseToAnyPublisher()
    }
    var focusDuration: TimeInterval { timer.duration }
    var focusRemaining: TimeInterval {
        guard let end = timer.end else { return timer.remaining }
        return min(Self.maxFocusSeconds, max(0, end.timeIntervalSince(now())))
    }
    var focusEndsAt: Date? { timer.end }
    var focusPhase: FocusPhase {
        if timer.end != nil { return focusRemaining > 0 ? .running : .completed }
        if timer.remaining == 0 { return .completed }
        return timer.paused == true ? .paused : .ready
    }
    var canSetFocusDuration: Bool { focusPhase == .ready || focusPhase == .completed }

    private struct Demand: OptionSet, Sendable {
        let rawValue: Int
        static let system = Self(rawValue: 1)
        static let battery = Self(rawValue: 2)
        static let disk = Self(rawValue: 4)
    }
    private struct SavedTimer: Codable {
        let duration: TimeInterval
        let remaining: TimeInterval
        let end: Date?
        // Earlier versions inferred pause from a shorter remaining time. The flag
        // also preserves a pause made immediately after the session started.
        var paused: Bool? = nil
        var displayID: String? = nil
        var reminderPending: Bool? = nil
        var didRing: Bool? = nil
    }

    private let file: URL
    private let readResources: @Sendable () -> SystemResourceSnapshot
    private let readBattery: @Sendable () -> ToolBatteryState
    private let now: () -> Date
    private var displays: [String: Demand] = [:]
    private var sampler: Task<Void, Never>?
    private var completion: Task<Void, Never>?

    init(directory: URL, readResources: @escaping @Sendable () -> SystemResourceSnapshot = { .read() },
         readBattery: @escaping @Sendable () -> ToolBatteryState = { .read() },
         now: @escaping () -> Date = Date.init) {
        self.readResources = readResources
        self.readBattery = readBattery
        self.now = now
        file = directory.appendingPathComponent("focus-timer.json")
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(SavedTimer.self, from: $0) }
        let duration = min(Self.maxFocusSeconds, max(60, saved?.duration ?? 1500))
        if let end = saved?.end {
            let date = now()
            let deadline = min(end, date.addingTimeInterval(Self.maxFocusSeconds))
            let seconds = max(0, deadline.timeIntervalSince(date))
            timer = SavedTimer(duration: duration, remaining: seconds, end: seconds > 0 ? deadline : nil,
                               displayID: saved?.displayID, reminderPending: seconds == 0 ? true : nil)
        } else {
            // An extended, paused session can have more time left than the next session's preset.
            let limit = saved?.paused == true ? Self.maxFocusSeconds : duration
            let remaining = min(limit, max(0, saved?.remaining ?? duration))
            timer = SavedTimer(duration: duration, remaining: remaining, end: nil,
                               paused: saved?.paused ?? (remaining > 0 && remaining < duration),
                               displayID: saved?.displayID, reminderPending: remaining == 0 ? saved?.reminderPending : nil,
                               didRing: saved?.didRing)
        }
        if focusReminderPending && saved?.end != nil { persistTimer() }
        scheduleCompletion()
    }

    func setFocusDuration(minutes: Int) {
        guard canSetFocusDuration, Self.focusMinuteRange.contains(minutes) else { return }
        let duration = TimeInterval(minutes * 60)
        guard duration != focusDuration || focusPhase == .completed else { return }
        timer = SavedTimer(duration: duration, remaining: duration, end: nil)
        persistTimer()
    }

    func canAdjustFocus(byMinutes minutes: Int) -> Bool {
        adjustedTimer(byMinutes: minutes) != nil
    }

    func adjustFocus(byMinutes minutes: Int) {
        guard let next = adjustedTimer(byMinutes: minutes) else { return }
        timer = next
        persistTimer()
        scheduleCompletion()
    }

    private func adjustedTimer(byMinutes minutes: Int) -> SavedTimer? {
        let date = now()
        let remaining = timer.end?.timeIntervalSince(date) ?? timer.remaining
        let inSession = remaining > 0 && (timer.end != nil || timer.paused == true)
        let current = inSession ? min(remaining, Self.maxFocusSeconds) : focusDuration
        let minimum: TimeInterval = inSession ? 0 : 60
        let target = min(Self.maxFocusSeconds, max(minimum, current + TimeInterval(minutes) * 60))
        guard ceil(target) != ceil(current) else { return nil }
        guard inSession else { return SavedTimer(duration: target, remaining: target, end: nil) }
        let deadline = timer.end != nil && target > 0 ? date.addingTimeInterval(target) : nil
        return SavedTimer(duration: focusDuration, remaining: target, end: deadline,
                          paused: deadline == nil && target > 0, displayID: focusDisplayID,
                          reminderPending: target == 0 ? true : nil)
    }

    func toggleFocus(on displayID: String? = nil) {
        if focusPhase == .running {
            let remaining = focusRemaining
            timer = SavedTimer(duration: focusDuration, remaining: remaining, end: nil, paused: remaining > 0,
                               displayID: focusDisplayID, reminderPending: remaining == 0 ? true : nil)
        } else {
            let remaining = focusRemaining > 0 ? focusRemaining : focusDuration
            let origin = focusPhase == .paused ? (focusDisplayID ?? displayID) : (displayID ?? focusDisplayID)
            timer = SavedTimer(duration: focusDuration, remaining: remaining, end: now().addingTimeInterval(remaining),
                               displayID: origin)
        }
        persistTimer()
        scheduleCompletion()
    }

    func endFocus() {
        completion?.cancel()
        timer = SavedTimer(duration: focusDuration, remaining: focusDuration, end: nil)
        persistTimer()
    }

    func takeFocusRing() -> Bool {
        guard focusReminderPending, timer.didRing != true else { return false }
        timer.didRing = true
        persistTimer()
        return true
    }

    private func persistTimer() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(timer).write(to: file, options: .atomic)
        } catch {
            NSLog("DualDock: could not save focus timer (%@)", (error as NSError).domain)
        }
    }

    /// The save file records a wall-clock deadline. Reconcile it on wake and
    /// clock changes as well as when the original sleep completes.
    func synchronizeFocusDeadline() {
        guard let end = focusEndsAt else { return }
        if end <= now() {
            completion?.cancel()
            timer = SavedTimer(duration: focusDuration, remaining: 0, end: nil,
                               displayID: focusDisplayID, reminderPending: true)
            persistTimer()
        } else {
            scheduleCompletion()
        }
    }

    private func scheduleCompletion() {
        completion?.cancel()
        guard let end = focusEndsAt else { return }
        let delay = max(0, end.timeIntervalSince(now()))
        completion = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.focusEndsAt == end else { return }
            self.synchronizeFocusDeadline()
        }
    }

    func setVisible(_ active: Bool, on display: String, system: Bool, battery: Bool, disk: Bool) {
        let previous = displays.values.reduce(Demand()) { $0.union($1) }
        var current = Demand()
        if active {
            if system { current.insert(.system) }
            if battery { current.insert(.battery) }
            if disk { current.insert(.disk) }
        }
        displays[display] = current.isEmpty ? nil : current
        let next = displays.values.reduce(Demand()) { $0.union($1) }
        guard next != previous else { return }
        sampler?.cancel()
        var retained = readings
        if !next.contains(.system) {
            retained.system = nil
            retained.cpuPercent = nil
        }
        if !next.contains(.battery) { retained.battery = .loading }
        if retained != readings { readings = retained }
        guard !next.isEmpty else { return }
        let readResources = self.readResources
        let readBattery = self.readBattery
        sampler = Task.detached(priority: .utility) { [weak self] in
            var previousCPU: LocalCPUTicks?
            var nextSlowRead = Date.distantPast
            while !Task.isCancelled {
                var cpu: Double?
                if next.contains(.system), let ticks = LocalCPUTicks.read() {
                    cpu = previousCPU.flatMap { ticks.utilization(since: $0) }
                    previousCPU = ticks
                }
                let resources = next.contains(.system) ? readResources() : nil
                let slow = Date() >= nextSlowRead
                let charge = slow && next.contains(.battery) ? readBattery() : nil
                let storage = slow && next.contains(.disk) ? Self.readDisk() : nil
                if slow { nextSlowRead = Date().addingTimeInterval(30) }
                guard !Task.isCancelled else { return }
                await self?.apply(cpu: cpu, resources: resources, charge: charge, storage: storage, demand: next, slow: slow)
                do { try await Task.sleep(for: .seconds(next.contains(.system) ? 2 : 30)) } catch { return }
            }
        }
    }

    private func apply(cpu: Double?, resources: SystemResourceSnapshot?, charge: ToolBatteryState?, storage: (free: Int64, total: Int64)?,
                       demand: Demand, slow: Bool) {
        guard !Task.isCancelled else { return }
        var sample = readings
        if demand.contains(.system) {
            if let cpu { sample.cpuPercent = cpu }
            sample.system = resources
        }
        if let charge { sample.battery = charge }
        if slow && demand.contains(.disk) {
            sample.diskAvailableBytes = storage?.free
            sample.diskTotalBytes = storage?.total
        }
        if readings != sample { readings = sample }
    }

    private nonisolated static func readDisk() -> (free: Int64, total: Int64)? {
        guard let values = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]),
              let total = values.volumeTotalCapacity,
              let free = values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init),
              total > 0, free >= 0 else { return nil }
        return (min(free, Int64(total)), Int64(total))
    }

    func stop() {
        sampler?.cancel()
        completion?.cancel()
        displays.removeAll()
    }

    deinit { sampler?.cancel(); completion?.cancel() }
}

enum ToolBatteryPowerSource: Equatable, Sendable {
    case battery, external, unknown
}

struct ToolBatteryReading: Equatable, Sendable {
    let percent: Double
    let powerSource: ToolBatteryPowerSource
    let charging: Bool
    let fullyCharged: Bool
}

enum ToolBatteryState: Equatable, Sendable {
    case loading, unavailable, notInstalled
    case reading(ToolBatteryReading)

    var reading: ToolBatteryReading? {
        if case let .reading(value) = self { return value }
        return nil
    }

    static func read() -> Self {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return .unavailable
        }
        let descriptions = sources.map { source in
            IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any]
        }
        return interpret(descriptions)
    }

    static func interpret(_ descriptions: [[String: Any]?]) -> Self {
        var complete = true
        for dictionary in descriptions {
            guard let info = dictionary, let type = info[kIOPSTypeKey] as? String else {
                complete = false
                continue
            }
            guard type == kIOPSInternalBatteryType, info[kIOPSIsPresentKey] as? Bool != false else { continue }
            guard let current = (info[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue,
                  let maximum = (info[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue,
                  current.isFinite, maximum.isFinite, maximum > 0, (0...maximum).contains(current)
            else { complete = false; continue }

            let source: ToolBatteryPowerSource
            switch info[kIOPSPowerSourceStateKey] as? String {
            case kIOPSBatteryPowerValue: source = .battery
            case kIOPSACPowerValue: source = .external
            default: source = .unknown
            }
            return .reading(.init(percent: (100 * (current / maximum)).rounded(), powerSource: source,
                                  charging: info[kIOPSIsChargingKey] as? Bool == true,
                                  fullyCharged: info[kIOPSIsChargedKey] as? Bool == true))
        }
        return complete ? .notInstalled : .unavailable
    }
}

struct LocalCPUTicks {
    let user, sys, idle, nice: UInt32

    func utilization(since old: Self) -> Double? {
        let work = UInt64(user &- old.user) + UInt64(sys &- old.sys) + UInt64(nice &- old.nice)
        let total = work + UInt64(idle &- old.idle)
        return total > 0 ? (100 * Double(work) / Double(total)).rounded() : nil
    }

    static func read() -> Self? {
        var info = host_cpu_load_info()
        let count = MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size
        var size = mach_msg_type_number_t(count)
        let port = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: count) {
                host_statistics(port, HOST_CPU_LOAD_INFO, $0, &size)
            }
        }
        guard result == KERN_SUCCESS, size == count else { return nil }
        let t = info.cpu_ticks
        return .init(user: t.0, sys: t.1, idle: t.2, nice: t.3)
    }
}

/// The amount currently in use and the corresponding physical or allocated capacity, in bytes.
struct SystemByteUsage: Equatable, Sendable {
    let used: UInt64
    let total: UInt64

    init?(used: UInt64, total: UInt64) {
        guard used <= total, total <= UInt64(Int64.max) else { return nil }
        self.used = used
        self.total = total
    }
}

struct SystemResourceSnapshot: Equatable, Sendable {
    let memory: SystemByteUsage?
    let swap: SystemByteUsage?

    static func read() -> Self {
        Self(memory: readMemory(), swap: readSwap())
    }

    // Anonymous resident pages (excluding reclaimable purgeable pages), wired pages,
    // and the physical pages occupied by the compressor. File-backed caches and the
    // larger, logical size of compressed content do not contribute to this total.
    static func memoryUsage(_ vm: vm_statistics64_data_t, pageBytes: UInt64, total: UInt64) -> SystemByteUsage? {
        guard pageBytes > 0, total > 0 else { return nil }
        let anonymous = UInt64(vm.internal_page_count) - UInt64(min(vm.purgeable_count, vm.internal_page_count))
        let pages = anonymous + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)
        let (used, overflow) = pages.multipliedReportingOverflow(by: pageBytes)
        guard !overflow else { return nil }
        return SystemByteUsage(used: used, total: total)
    }

    private static func readMemory() -> SystemByteUsage? {
        var statistics = vm_statistics64_data_t()
        let capacity = MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let port = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(port, HOST_VM_INFO64, $0, &count)
            }
        }
        // Newer SDKs append fields. A reply from an older kernel is valid if it
        // contains all the fields used above, including internal_page_count.
        guard result == KERN_SUCCESS,
              let offset = MemoryLayout<vm_statistics64_data_t>.offset(of: \.internal_page_count),
              Int(count) * MemoryLayout<integer_t>.size >= offset + MemoryLayout<natural_t>.size else { return nil }
        return memoryUsage(statistics, pageBytes: UInt64(vm_kernel_page_size), total: ProcessInfo.processInfo.physicalMemory)
    }

    private static func readSwap() -> SystemByteUsage? {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0,
              size == MemoryLayout<xsw_usage>.size else { return nil }
        return SystemByteUsage(used: swap.xsu_used, total: swap.xsu_total)
    }
}
