import AppKit
import ApplicationServices
import DualDockCore
import Darwin

extension NSRunningApplication {
    /// Finder and some helper apps have no LaunchServices launch date. Use the
    /// kernel birth time for both capture and revalidation of a process identity.
    nonisolated var dockProcessStart: Date? {
        let pid = processIdentifier
        guard pid > 0, !isTerminated else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_start_tvsec > 0 else { return launchDate }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }
}

/// Shared only between the main actor and the serial recovery queue.
final class ActivationRecoveryCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

/// Resolves an application click at the time of the click, without persisting PIDs.
@MainActor
final class ApplicationActivationService {
    struct Process: Equatable, Sendable {
        let pid: pid_t
        let bundleIdentifier: String?
        let bundlePath: String?
        let launchDate: Date?
        let regular: Bool
        let active: Bool
        let terminated: Bool
    }

    enum WindowRestoreResult: Sendable { case raised, noWindow, unavailable }
    typealias OpenCompletion = @MainActor (Process?, String?) -> Void
    struct WindowCandidate: Sendable {
        let token: Int
        let minimized: Bool
    }

    struct Environment {
        var processes: () -> [Process]
        var windowOrder: () -> [pid_t]
        var activate: (Process) -> Bool
        var restoreWindow: (Process) -> WindowRestoreResult
        var fileExists: (URL) -> Bool
        var openApplication: (URL, @escaping OpenCompletion) -> Void
        var recoverAfterOpen: @Sendable (Process, ActivationRecoveryCancellation) -> Void = { _, _ in }

        static var system: Environment {
            Environment(
                processes: { NSWorkspace.shared.runningApplications.map(Self.snapshot) },
                windowOrder: {
                    let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                         kCGNullWindowID) as? [[String: Any]] ?? []
                    return rows.compactMap { row in
                        guard row[kCGWindowLayer as String] as? Int == 0,
                              let pid = row[kCGWindowOwnerPID as String] as? Int else { return nil }
                        return pid_t(pid)
                    }
                },
                activate: { process in
                    guard let app = Self.liveApplication(matching: process) else { return false }
                    app.unhide()
                    return app.activate(options: [.activateAllWindows])
                },
                restoreWindow: { Self.restoreWindow(of: $0) },
                fileExists: { FileManager.default.fileExists(atPath: $0.path) },
                openApplication: { url, completion in
                    let options = NSWorkspace.OpenConfiguration()
                    options.activates = true
                    options.allowsRunningApplicationSubstitution = false
                    NSWorkspace.shared.openApplication(at: url, configuration: options) { app, error in
                        Task { @MainActor in completion(app.map(Self.snapshot), error?.localizedDescription) }
                    }
                }, recoverAfterOpen: { process, cancellation in
                    Self.recoverAfterOpen(process, cancellation: cancellation)
                })
        }

        private static func snapshot(_ app: NSRunningApplication) -> Process {
            Process(pid: app.processIdentifier, bundleIdentifier: app.bundleIdentifier,
                    bundlePath: app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path,
                    launchDate: app.dockProcessStart, regular: app.activationPolicy == .regular,
                    active: app.isActive, terminated: app.isTerminated)
        }

        private static func liveApplication(matching expected: Process) -> NSRunningApplication? {
            guard let app = NSRunningApplication(processIdentifier: expected.pid), !app.isTerminated else { return nil }
            let live = snapshot(app)
            guard live.bundleIdentifier == expected.bundleIdentifier, live.bundlePath == expected.bundlePath,
                  live.launchDate == expected.launchDate, live.regular == expected.regular else { return nil }
            return app
        }

        /// Native reopen remains authoritative. Only recover a known focused/main
        /// window if it still has no visible content window after that request.
        /// All AX IPC runs off the main actor, and never changes a window frame or
        /// its fullscreen attribute.
        private static func recoverAfterOpen(_ process: Process, cancellation: ActivationRecoveryCancellation) {
            let deadline = ProcessInfo.processInfo.systemUptime + 0.3
            func allowed() -> Bool {
                !cancellation.isCancelled && ProcessInfo.processInfo.systemUptime < deadline
                    && liveApplication(matching: process)?.isActive == true
            }
            guard allowed(), AXIsProcessTrusted() else { return }
            guard let visible = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return }
            if ApplicationActivationService.hasVisibleContentWindow(processID: process.pid, windows: visible) { return }
            let application = AXUIElementCreateApplication(process.pid)
            func read(_ element: AXUIElement, _ attribute: CFString) -> CFTypeRef? {
                guard allowed() else { return nil }
                AXUIElementSetMessagingTimeout(element, Float(min(0.03, max(0.001, deadline - ProcessInfo.processInfo.systemUptime))))
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, attribute, &value) == .success ? value : nil
            }
            func element(_ value: CFTypeRef?) -> AXUIElement? {
                guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
                return (value as! AXUIElement)
            }
            // AXWindows may be empty for a fullscreen window in another Space.
            // The fresh explicit references can still identify that exact window.
            let focused = element(read(application, kAXFocusedWindowAttribute as CFString))
            guard let window = focused ?? element(read(application, kAXMainWindowAttribute as CFString)) else { return }
            var pid: pid_t = 0
            guard AXUIElementGetPid(window, &pid) == .success, pid == process.pid,
                  read(window, kAXRoleAttribute as CFString) as? String == kAXWindowRole as String,
                  read(window, kAXSubroleAttribute as CFString) as? String == kAXStandardWindowSubrole as String,
                  let minimized = read(window, kAXMinimizedAttribute as CFString) as? Bool,
                  let id = ActivationWindowIdentity.windowID(window), allowed() else { return }
            func ownedWindow() -> [String: Any]? {
                VerifiedWindowActivation.sourceRow(windowID: id, pid: process.pid)
            }
            guard let source = ownedWindow(), allowed() else { return }
            if !minimized, (source[kCGWindowIsOnscreen as String] as? Bool) == true { return }
            // A new focus choice must win over this asynchronous recovery.
            let currentFocused = element(read(application, kAXFocusedWindowAttribute as CFString))
            if let currentFocused, !CFEqual(currentFocused, window) { return }
            if currentFocused == nil {
                guard let currentMain = element(read(application, kAXMainWindowAttribute as CFString)),
                      CFEqual(currentMain, window) else { return }
            }
            guard ownedWindow() != nil, allowed() else { return }
            AXUIElementSetMessagingTimeout(window, Float(min(0.03, max(0.001, deadline - ProcessInfo.processInfo.systemUptime))))
            if minimized {
                guard AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success else { return }
            }
            guard allowed() else { return }
            AXUIElementSetMessagingTimeout(application, Float(min(0.03, max(0.001, deadline - ProcessInfo.processInfo.systemUptime))))
            _ = AXUIElementSetAttributeValue(application, kAXFocusedWindowAttribute as CFString, window)
            guard allowed() else { return }
            guard ownedWindow() != nil, allowed() else { return }
            AXUIElementSetMessagingTimeout(window, Float(min(0.03, max(0.001, deadline - ProcessInfo.processInfo.systemUptime))))
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }

        private static func restoreWindow(of process: Process) -> WindowRestoreResult {
            guard AXIsProcessTrusted(), liveApplication(matching: process) != nil else { return .unavailable }
            // A click may target an unresponsive helper. Bound AX work, and never
            // use another process/window when this process cannot respond.
            let deadline = ProcessInfo.processInfo.systemUptime + 0.3
            let application = AXUIElementCreateApplication(process.pid)
            AXUIElementSetMessagingTimeout(application, 0.04)
            func read(_ element: AXUIElement, _ attribute: CFString) -> CFTypeRef? {
                guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, attribute, &value) == .success ? value : nil
            }
            guard let windows = read(application, kAXWindowsAttribute as CFString) as? [AXUIElement] else { return .unavailable }
            if windows.isEmpty { return .noWindow }
            func element(_ value: CFTypeRef?) -> AXUIElement? {
                guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
                return (value as! AXUIElement)
            }
            let focused = element(read(application, kAXFocusedWindowAttribute as CFString))
            let main = element(read(application, kAXMainWindowAttribute as CFString))
            func token(_ value: AXUIElement?) -> Int? {
                value.flatMap { value in windows.firstIndex { CFEqual($0, value) } }
            }
            if focused != nil && token(focused) == nil { return .unavailable }
            if focused == nil && main != nil && token(main) == nil { return .unavailable }
            var candidates: [WindowCandidate] = []
            for (index, window) in windows.enumerated() {
                guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                var pid: pid_t = 0
                guard AXUIElementGetPid(window, &pid) == .success, pid == process.pid else { continue }
                AXUIElementSetMessagingTimeout(window, 0.04)
                guard read(window, kAXRoleAttribute as CFString) as? String == kAXWindowRole as String,
                      read(window, kAXSubroleAttribute as CFString) as? String == kAXStandardWindowSubrole as String,
                      let minimized = read(window, kAXMinimizedAttribute as CFString) as? Bool else { continue }
                candidates.append(WindowCandidate(token: index, minimized: minimized))
            }
            guard ProcessInfo.processInfo.systemUptime < deadline,
                  let selected = ApplicationActivationService.windowTarget(
                    candidates: candidates, focused: token(focused), main: token(main)),
                  liveApplication(matching: process) != nil else { return .unavailable }
            let window = windows[selected]
            if candidates.first(where: { $0.token == selected })?.minimized == true {
                guard AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success else {
                    return .unavailable
                }
            }
            guard ProcessInfo.processInfo.systemUptime < deadline,
                  liveApplication(matching: process) != nil else { return .unavailable }
            _ = AXUIElementSetAttributeValue(application, kAXFocusedWindowAttribute as CFString, window)
            guard ProcessInfo.processInfo.systemUptime < deadline else { return .unavailable }
            return AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success ? .raised : .unavailable
        }
    }

    private let environment: Environment
    private let recoveryQueue = DispatchQueue(label: "local.ronny.DualDock.activation-recovery", qos: .userInitiated)
    private var generation: UInt64 = 0
    private var pendingRecovery: ActivationRecoveryCancellation?
    init(environment: Environment = .system) { self.environment = environment }
    deinit { pendingRecovery?.cancel() }

    func cancelPendingRecovery() {
        generation &+= 1
        pendingRecovery?.cancel()
        pendingRecovery = nil
    }

    func open(_ app: AppReference, at url: URL, onFailure: @escaping (LocalizedNotice) -> Void) {
        cancelPendingRecovery()
        let canonicalURL = url.standardizedFileURL.resolvingSymlinksInPath()
        // Ordinary apps need their native reopen event, including when every
        // window is minimized or Accessibility data is unavailable. Only an
        // managed embedded helper requires process-specific activation instead.
        guard Self.isEmbedded(canonicalURL) else {
            openBundle(app, at: url, onFailure: onFailure)
            return
        }
        let expectedPath = canonicalURL.path
        let matches = environment.processes().filter {
            !$0.terminated && $0.bundlePath == expectedPath
                && ($0.bundleIdentifier == app.id || app.id == app.path)
        }
        let regular = matches.filter(\.regular)
        if !regular.isEmpty {
            guard let process = Self.processTarget(candidates: regular, windowOrder: environment.windowOrder()) else {
                onFailure(LocalizedNotice("\(app.name) 有多个运行实例，暂时无法准确确定目标窗口。请从窗口预览中选择。", "Multiple instances of \(app.name) are running. Choose the window from its preview."))
                return
            }
            // A host can ship independent GUI tools in Contents/Applications.
            // DeviceHub, for example, can keep its regular process alive with
            // no window. Activating that PID does not send a reopen event.
            if matches.count == 1, Self.isBundledApplication(canonicalURL) {
                openBundle(app, at: canonicalURL, onFailure: onFailure)
                return
            }
            let activated = environment.activate(process)
            let restored = environment.restoreWindow(process)
            if !activated && restored != .raised {
                onFailure(LocalizedNotice("无法切换到 \(app.name) 的现有窗口，请稍后重试。", "Couldn’t switch to an open window in \(app.name). Try again."))
            }
            return
        }
        onFailure(LocalizedNotice("\(app.name) 没有可切换的运行窗口，请先从所属应用中打开。", "\(app.name) has no available windows. Open a window from its parent app."))
    }

    nonisolated static func processTarget(candidates: [Process], windowOrder: [pid_t]) -> Process? {
        guard !candidates.isEmpty else { return nil }
        let active = candidates.filter(\.active)
        if active.count == 1 { return active[0] }
        if candidates.count == 1 { return candidates[0] }
        for pid in windowOrder {
            if let candidate = candidates.first(where: { $0.pid == pid }) { return candidate }
        }
        return nil
    }

    nonisolated static func windowTarget(candidates: [WindowCandidate], focused: Int?, main: Int?) -> Int? {
        if let focused { return candidates.contains(where: { $0.token == focused }) ? focused : nil }
        if let main { return candidates.contains(where: { $0.token == main }) ? main : nil }
        let visible = candidates.filter { !$0.minimized }
        if visible.count == 1 { return visible[0].token }
        return candidates.count == 1 ? candidates[0].token : nil
    }

    /// Input is a fresh onscreen WindowServer snapshot. Tiny Electron titlebar
    /// helper surfaces are not evidence that the editor window is already shown.
    nonisolated static func hasVisibleContentWindow(processID: pid_t, windows: [[String: Any]]) -> Bool {
        windows.contains { row in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processID,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (row[kCGWindowIsOnscreen as String] as? Bool) != false,
                  ((row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0.05,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  !frame.isNull, !frame.isInfinite, frame.minX.isFinite, frame.minY.isFinite,
                  frame.width.isFinite, frame.height.isFinite else { return false }
            return frame.width >= 80 && frame.height >= 80
        }
    }

    /// An explicitly packaged GUI application, distinct from a helper in
    /// Frameworks, Helpers, MacOS, or another private location.
    nonisolated static func isBundledApplication(_ url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        let contents = directory.deletingLastPathComponent()
        return url.pathExtension.lowercased() == "app" && directory.lastPathComponent == "Applications"
            && contents.lastPathComponent == "Contents" && contents.deletingLastPathComponent().pathExtension.lowercased() == "app"
    }

    nonisolated static func isEmbedded(_ url: URL) -> Bool {
        url.deletingLastPathComponent().pathComponents.contains { $0.lowercased().hasSuffix(".app") }
    }

    private func openBundle(_ app: AppReference, at url: URL, onFailure: @escaping (LocalizedNotice) -> Void) {
        guard environment.fileExists(url) else {
            onFailure(LocalizedNotice("找不到 \(app.name)，请重新添加该应用。", "Couldn’t find \(app.name). Add the app again."))
            return
        }
        let request = generation
        let expectedPath = url.standardizedFileURL.resolvingSymlinksInPath().path
        environment.openApplication(url) { [weak self] process, error in
            if let error { onFailure(LocalizedNotice("无法打开 \(app.name)：\(error)", "Couldn’t open \(app.name): \(error)")) }
            guard error == nil, let self, self.generation == request,
                  let process, process.regular, !process.terminated,
                  process.bundlePath == expectedPath,
                  process.bundleIdentifier == app.id || app.id == app.path else { return }
            let cancellation = ActivationRecoveryCancellation()
            self.pendingRecovery = cancellation
            let recover = self.environment.recoverAfterOpen
            // Completion reports launch status, not completed activation. Give
            // the main run loop a turn; recovery checks the live isActive value
            // after this bounded grace period rather than this stale snapshot.
            self.recoveryQueue.asyncAfter(deadline: .now() + .milliseconds(100)) {
                guard !cancellation.isCancelled else { return }
                autoreleasepool { recover(process, cancellation) }
            }
        }
    }
}

enum ActivationWindowIdentity {
    typealias Function = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    static let function: Function? = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: Function.self)
    }()
    static func windowID(_ element: AXUIElement) -> CGWindowID? {
        guard let function else { return nil }
        var id: CGWindowID = 0
        return function(element, &id) == .success && id != 0 ? id : nil
    }
}

/// A captured image may belong to a real WindowServer window that the
/// application hasn't published through Accessibility. The application may
/// also have ordered that window out, which requires its native reopen event.
@MainActor
enum VerifiedWindowActivation {
    private enum Exposure { case notListed, orderedOut, background, front }

    /// LaunchServices can give a background worker its parent's bundle URL
    /// (e.g. WeChat's wxplayer). A visibly distinct helper executable cannot
    /// handle an app reopen. Keep ambiguous or actual second instances.
    nonisolated static func isIncidentalWorker(regular: Bool, bundleID: String?, ownerID: String?,
                                               executable: URL?, ownerExecutable: URL?) -> Bool {
        guard !regular, bundleID == nil || bundleID != ownerID, let executable, let ownerExecutable else { return false }
        return executable.standardizedFileURL.resolvingSymlinksInPath() != ownerExecutable.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// A targeted optionIncludingWindow query can return no rows for a window
    /// that the app has ordered out. The all-windows snapshot retains its ID.
    nonisolated private static func rows() -> [[String: Any]]? {
        CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    }

    nonisolated static func sourceRow(windowID: CGWindowID, pid: pid_t, layer: Int = 0) -> [String: Any]? {
        guard let snapshot = rows() else { return nil }
        return sourceRow(in: snapshot, windowID: windowID, pid: pid, layer: layer)
    }

    nonisolated private static func sourceRow(in snapshot: [[String: Any]], windowID: CGWindowID, pid: pid_t, layer: Int = 0) -> [String: Any]? {
        snapshot.first {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
                && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                && ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == layer
        }
    }

    nonisolated static func orderedOnscreenRows() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
    }

    nonisolated private static func contentFrame(_ row: [String: Any], layer: Int = 0) -> CGRect? {
        guard (row[kCGWindowLayer as String] as? NSNumber)?.intValue == layer,
              (row[kCGWindowIsOnscreen as String] as? Bool) != false,
              ((row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0.05,
              let bounds = row[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              !frame.isInfinite, !frame.isNull, frame.minX.isFinite, frame.minY.isFinite,
              frame.width.isFinite, frame.height.isFinite, frame.width >= 80, frame.height >= 50 else { return nil }
        return frame
    }

    /// WindowServer only nominates same-process companions. Matching bounds
    /// alone cannot distinguish two documents opened in the same location.
    nonisolated static func possibleCompanions(windowID: CGWindowID, pid: pid_t,
                                               in ordered: [[String: Any]]) -> Set<CGWindowID> {
        guard let row = sourceRow(in: ordered, windowID: windowID, pid: pid), let target = contentFrame(row) else { return [] }
        return Set(ordered.compactMap { candidate -> CGWindowID? in
            guard (candidate[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  let id = (candidate[kCGWindowNumber as String] as? NSNumber)?.uint32Value, id != windowID,
                  let frame = contentFrame(candidate), PreviewWindowPolicy.coincident(frame, target) else { return nil }
            return id
        })
    }

    /// App reopen has no window-ID argument. For a covered window we can
    /// use it only if this exact document is the app's sole visible content.
    nonisolated static func isSoleVisibleContent(windowID: CGWindowID, pid: pid_t, in ordered: [[String: Any]],
                                                 companions: Set<CGWindowID> = []) -> Bool {
        let ignored = companions.isEmpty ? [] : companions.intersection(possibleCompanions(windowID: windowID, pid: pid, in: ordered))
        let own = ordered.filter {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid && contentFrame($0) != nil
                && !ignored.contains(($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0)
        }
        return own.count == 1 && (own[0][kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
    }

    /// Window ordering is front to back. A document on a different display
    /// can lead the global list without obscuring the target. Within one app,
    /// selecting a different document must still bring that exact document forward.
    nonisolated static func isExposed(windowID: CGWindowID, pid: pid_t, in ordered: [[String: Any]],
                                      companions: Set<CGWindowID> = [], targetLayer: Int = 0) -> Bool {
        guard let index = ordered.firstIndex(where: {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID &&
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
        }), let target = contentFrame(ordered[index], layer: targetLayer) else { return false }
        return !ordered[..<index].contains { row in
            guard let other = contentFrame(row, layer: targetLayer) else { return false }
            if (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid {
                let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value
                return !(id.map(companions.contains) == true && PreviewWindowPolicy.coincident(other, target))
            }
            let overlap = other.intersection(target)
            return overlap.width > 1 && overlap.height > 1
        }
    }

    static func raise(windowID: CGWindowID, pid: pid_t, launchDate: Date?,
                      applicationPath: String?, expectedApp: AppReference, reopenOrderedOut: Bool = true,
                      didReopen: (() -> Void)? = nil, nativeTargetConfirmed: Bool = false,
                      targetLayer: Int = 0, restoredWindow: Bool = false, stableFor: TimeInterval = 0, proxyFront: () -> Bool = { false },
                      isCurrent: @escaping @Sendable () -> Bool = { true }) async -> Bool {
        guard windowID != 0, let launchDate, let applicationPath,
              let app = NSRunningApplication(processIdentifier: pid),
              let url = app.bundleURL, !Task.isCancelled else { return false }
        func live() -> Bool {
            guard !Task.isCancelled, isCurrent(), !app.isTerminated else { return false }
            return WindowCloseTargetPolicy.matchesApplication(expected: expectedApp,
                capturedPath: applicationPath, capturedLaunchDate: launchDate,
                liveBundleID: app.bundleIdentifier, livePath: app.bundleURL?.path, liveLaunchDate: app.dockProcessStart)
        }
        var inspected: Set<CGWindowID> = []
        var companions: Set<CGWindowID> = []
        var verifiedLayer = targetLayer
        func exposure(acceptProxy: Bool = false) async -> Exposure? {
            guard live(), let snapshot = rows() else { return nil }
            // WindowServer parks minimized panels at layer zero. Restoration can
            // return the same window to its app's chosen level asynchronously.
            if restoredWindow, verifiedLayer == 0,
               sourceRow(in: snapshot, windowID: windowID, pid: pid, layer: WindowCompanionInspector.primaryPanelLevel) != nil {
                let proved = await Task.detached(priority: .userInitiated) {
                    let deadline = ProcessInfo.processInfo.systemUptime + 0.25
                    return WindowCompanionInspector.primaryPanelID(pid: pid, in: snapshot,
                        allowed: { isCurrent() && ProcessInfo.processInfo.systemUptime < deadline }) == windowID
                }.value
                guard live() else { return nil }
                if proved { verifiedLayer = WindowCompanionInspector.primaryPanelLevel }
            }
            guard let row = sourceRow(in: snapshot, windowID: windowID, pid: pid, layer: verifiedLayer) else { return .notListed }
            guard (row[kCGWindowIsOnscreen as String] as? Bool) == true else { return .orderedOut }
            guard (app.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid) ||
                    (acceptProxy && proxyFront()) else { return .background }
            var rows = orderedOnscreenRows()
            let candidates: Set<CGWindowID> = verifiedLayer == 0 ? possibleCompanions(windowID: windowID, pid: pid, in: rows) : []
            if candidates != inspected {
                inspected = candidates
                companions = await Task.detached(priority: .userInitiated) {
                    let deadline = ProcessInfo.processInfo.systemUptime + 0.25
                    return WindowCompanionInspector.confirmed(for: windowID, pid: pid, candidates: candidates,
                        allowed: { isCurrent() && ProcessInfo.processInfo.systemUptime < deadline })
                }.value
                guard live() else { return nil }
                guard (app.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                    || (acceptProxy && proxyFront()) else { return .background }
                rows = orderedOnscreenRows()
            }
            return isExposed(windowID: windowID, pid: pid, in: rows, companions: companions, targetLayer: verifiedLayer) ? .front : .background
        }
        let previousFront = NSWorkspace.shared.frontmostApplication?.processIdentifier
        func focusStillBelongsToRequest() -> Bool {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            return front == previousFront || front == pid || proxyFront()
        }
        func reopen() async -> Bool {
            // A path-based reopen is ambiguous if several instances own that path.
            let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
            guard app.activationPolicy == .regular,
                  (!canonical.deletingLastPathComponent().pathComponents.contains(where: { $0.lowercased().hasSuffix(".app") })
                    || ApplicationActivationService.isBundledApplication(canonical)) else { return false }
            let instances = NSWorkspace.shared.runningApplications.filter {
                !$0.isTerminated && $0.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == canonical
                    && !isIncidentalWorker(regular: $0.activationPolicy == .regular, bundleID: $0.bundleIdentifier,
                        ownerID: app.bundleIdentifier, executable: $0.executableURL, ownerExecutable: app.executableURL)
            }
            guard instances.count == 1, instances.first?.processIdentifier == pid, live(), focusStillBelongsToRequest() else { return false }
            let options = NSWorkspace.OpenConfiguration()
            options.activates = true
            options.allowsRunningApplicationSubstitution = false
            guard let opened = try? await NSWorkspace.shared.openApplication(at: canonical, configuration: options),
                  opened.processIdentifier == pid, opened.dockProcessStart == launchDate, live() else { return false }
            didReopen?()
            return true
        }
        // Only a freshly matched AX object can bridge a missing CG record
        // during a Space transition; a cached or preview ID alone cannot.
        guard let initial = await exposure(), initial != .notListed || nativeTargetConfirmed else { return false }
        if initial == .front && stableFor == 0 { return true }
        var didRequestReopen = false
        if initial == .orderedOut && reopenOrderedOut {
            didRequestReopen = true
            guard await reopen() else { return false }
        } else {
            guard live() else { return false }
            _ = app.unhide()
            _ = app.activate(options: [])
        }
        // A successful application activation alone cannot confirm which of
        // its windows came forward. Recheck the original window after reopen.
        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + 0.8
        var attempts = 0
        var exposedSince: TimeInterval?
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard let current = await exposure(acceptProxy: true), current != .notListed || nativeTargetConfirmed else { return false }
            if current == .front {
                let now = ProcessInfo.processInfo.systemUptime
                let since = exposedSince ?? now
                if now - since >= stableFor { return true }
                exposedSince = since
                do { try await Task.sleep(nanoseconds: 40_000_000) }
                catch { return false }
                continue
            }
            exposedSince = nil
            guard focusStillBelongsToRequest() else { return false }
            if verifiedLayer == 0, !didRequestReopen, current == .background, ProcessInfo.processInfo.systemUptime >= start + 0.3,
               isSoleVisibleContent(windowID: windowID, pid: pid, in: orderedOnscreenRows(), companions: companions) {
                didRequestReopen = true
                _ = await reopen()
                continue
            }
            // An accepted AX action can be ignored while activation or a Space
            // switch is in flight. Allow one later retry for the same window.
            if attempts < 2, ProcessInfo.processInfo.systemUptime >= start + Double(attempts) * 0.20,
               AXIsProcessTrusted() {
                attempts += 1
                await raiseAccessibleWindow(id: windowID, pid: pid, launchDate: launchDate, isCurrent: isCurrent)
            }
            do { try await Task.sleep(nanoseconds: 40_000_000) }
            catch { return false }
        }
        return await exposure(acceptProxy:true) == .front &&
            (stableFor == 0 || exposedSince.map { ProcessInfo.processInfo.systemUptime - $0 >= stableFor } == true)
    }

    private static func raiseAccessibleWindow(id: CGWindowID, pid: pid_t, launchDate: Date,
                                              isCurrent: @escaping @Sendable () -> Bool) async {
        let cancellation = ActivationRecoveryCancellation()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { continuation.resume() }
                    let deadline = ProcessInfo.processInfo.systemUptime + 0.10
                    func current() -> Bool {
                        !cancellation.isCancelled && isCurrent() && ProcessInfo.processInfo.systemUptime < deadline
                            && NSRunningApplication(processIdentifier: pid)?.dockProcessStart == launchDate
                    }
                    let app = AXUIElementCreateApplication(pid)
                    AXUIElementSetMessagingTimeout(app, 0.04)
                    var value: CFTypeRef?
                    guard current(), AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
                          let windows = value as? [AXUIElement] else { return }
                    for window in windows {
                        guard current() else { break }
                        AXUIElementSetMessagingTimeout(window, 0.03)
                        guard ActivationWindowIdentity.windowID(window) == id, current() else { continue }
                        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                        return
                    }
                }
            }
        } onCancel: { cancellation.cancel() }
    }
}
