import AppKit
import Combine

@MainActor
final class AIQuotaService: ObservableObject {
    struct Environment {
        var codex: @Sendable (String?) async throws -> AIQuotaSnapshot
        var now: () -> Date = Date.init
        var claudeSettings: URL
        var executable: URL?
        var captureDirectory: URL? = nil
        var antigravity: @Sendable () async throws -> AIQuotaSnapshot = { throw AIQuotaError.unavailable }
        var claude: @Sendable () async throws -> AIQuotaSnapshot = { throw AIQuotaError.unavailable }
        var cursor: @Sendable (CursorQuotaSource) async throws -> AIQuotaSnapshot = { _ in throw AIQuotaError.unavailable }

        static var system: Self {
            Self(codex: { path in
                guard let bin = await AIQuotaCodex.executable(legacyPath: path) else { throw AIQuotaError.notInstalled }
                return try await AIQuotaCodex.read(binary:bin)
            }, claudeSettings:AIQuotaClaudeBridge.settingsFile, executable:Bundle.main.executableURL,
               captureDirectory:AIQuotaClaudeBridge.runtimeDirectory, antigravity: { try await AIQuotaAntigravity.read() },
               claude: { try await AIQuotaClaude.read() }, cursor: { try await AIQuotaCursor.read(source: $0) })
        }
    }

    private struct FailedCheck: Codable {
        let at: Date
        let issue: String
        let retryDelay: TimeInterval?
    }

    private struct CachedReading: Codable {
        let snapshot: AIQuotaSnapshot
        let checkedAt: Date
        var failure: FailedCheck?
    }

    private struct Settings: Codable {
        var codexEnabled = false
        var codexPath: String?
        var cursorSource: CursorQuotaSource?
        var pins: [String:String] = [:]
        // Build 45 and earlier stored manually imported Gemini CLI readings here.
        var gemini: AIQuotaSnapshot?
        // Optional for older installations. Cache only parsed limits, not the
        // client's response, account identifiers, or credentials.
        var liveReadings: [String: CachedReading]?
        var refreshIntervals: [String: String]?
        var claudeNeedsSignIn: Bool?
    }

    let directory: URL
    private let env: Environment
    private var settings: Settings
    private let settingsFile: URL
    @Published private(set) var snapshots: [AIQuotaProvider:AIQuotaSnapshot] = [:]
    @Published private(set) var issues: [AIQuotaProvider:AIQuotaError] = [:]
    var codexBusy: Bool { pendingReads.contains(.codex) }
    @Published private var pendingReads = Set<AIQuotaProvider>()
    @Published private(set) var claudeFromStatusLine = false
    private var permitsClaudeFallback = true
    var antigravityBusy: Bool { pendingReads.contains(.gemini) }
    var cursorSource: CursorQuotaSource? { settings.cursorSource }
    func isRefreshing(_ provider: AIQuotaProvider) -> Bool {
        pendingReads.contains(provider)
    }
    var importedGeminiSnapshot: AIQuotaSnapshot? { settings.gemini }
    private var reads: [AIQuotaProvider: Task<Void, Never>] = [:]
    @Published private(set) var claudeToken: UUID?
    @Published private var revision = 0
    private var visible: [String:Set<AIQuotaProvider>] = [:]
    private var details: [UUID:AIQuotaProvider] = [:]
    private var clock: Task<Void,Never>?
    private var lastChecks: [AIQuotaProvider: Date] = [:]
    private var failures: [AIQuotaProvider: FailedCheck] = [:]
    private var lastClaudeBytes: Data?
    private var savingAllowed = true

    init(directory: URL, environment: Environment = .system) {
        self.directory = directory
        self.env = environment
        settingsFile = directory.appendingPathComponent("ai-quota-settings.json")
        if FileManager.default.fileExists(atPath:settingsFile.path) {
            if let bytes = try? Data(contentsOf:settingsFile), let restored = try? JSONDecoder().decode(Settings.self,from:bytes) {
                settings = restored
            } else {
                settings = Settings(); savingAllowed = false
            }
        } else { settings = Settings() }
        claudeToken = AIQuotaClaudeBridge.connection(in:directory)?.token
        for provider in AIQuotaProvider.allCases {
            guard let entry = settings.liveReadings?[provider.rawValue],
                  provider != .codex || settings.codexEnabled,
                  provider != .cursor || settings.cursorSource != nil,
                  provider != .claude || settings.claudeNeedsSignIn != true else { continue }
            snapshots[provider] = entry.snapshot
            lastChecks[provider] = entry.failure?.at ?? entry.checkedAt
            if let failure = entry.failure {
                failures[provider] = failure
                issues[provider] = AIQuotaError(rawValue: failure.issue) ?? .unavailable
            }
        }
        permitsClaudeFallback = settings.claudeNeedsSignIn != true && snapshots[.claude] == nil
    }

    func refreshInterval(for provider: AIQuotaProvider) -> AIQuotaRefreshInterval {
        settings.refreshIntervals?[provider.rawValue].flatMap(AIQuotaRefreshInterval.init(rawValue:)) ?? .fiveHours
    }

    func setRefreshInterval(_ value: AIQuotaRefreshInterval, for provider: AIQuotaProvider) {
        guard value != refreshInterval(for: provider) else { return }
        var next = settings
        var intervals = next.refreshIntervals ?? [:]
        intervals[provider.rawValue] = value.rawValue
        next.refreshIntervals = intervals
        if persist(next, for: provider) { sync() }
    }

    /// Refresh at a reset even if the interval is longer. A client returning
    /// that same past deadline won't schedule a second fetch for it.
    private func isDue(_ provider: AIQuotaProvider) -> Bool {
        guard let interval = refreshInterval(for: provider).timeInterval else { return false }
        guard let checked = lastChecks[provider] else { return true }
        let now = env.now()
        let delay = min(interval, failures[provider]?.retryDelay ?? interval)
        if now < checked || now.timeIntervalSince(checked) >= delay { return true }
        return snapshots[provider]?.windows.contains { window in
            guard let reset = window.reset else { return false }
            return reset > checked && reset <= now
        } ?? false
    }

    func openCard(_ provider: AIQuotaProvider) {
        let firstRead = lastChecks[provider] == nil && snapshots[provider] == nil
        if firstRead || isDue(provider) { refresh(provider) }
    }

    func isConnected(_ provider:AIQuotaProvider) -> Bool {
        switch provider {
        case .codex: return settings.codexEnabled
        case .claude: return claudeToken != nil || snapshots[.claude] != nil
        case .cursor: return settings.cursorSource != nil
        case .gemini: return snapshots[.gemini] != nil
        }
    }

    func setVisible(_ providers:Set<AIQuotaProvider>, on display:String) {
        guard (visible[display] ?? []) != providers else { return }
        if providers.isEmpty { visible.removeValue(forKey:display) } else { visible[display] = providers }
        sync()
    }
    func setDetail(_ provider:AIQuotaProvider?, id:UUID) { details[id] = provider; sync() }
    private var demand: Set<AIQuotaProvider> { visible.values.reduce(Set(details.values),{ $0.union($1) }) }

    private func sync() {
        if !demand.contains(where: wantsAutomaticUpdates) { clock?.cancel();clock = nil;return }
        tick()
        if clock == nil {
            clock = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for:.seconds(15)) } catch { break }
                    guard let self else { return }
                    self.tick()
                }
            }
        }
    }

    private func wantsAutomaticUpdates(_ provider: AIQuotaProvider) -> Bool {
        refreshInterval(for: provider) != .manual && (isConnected(provider) || failures[provider]?.retryDelay != nil)
    }

    private func tick() {
        if demand.contains(.claude), refreshInterval(for: .claude) != .manual,
           claudeToken != nil, permitsClaudeFallback, !isRefreshing(.claude) { readClaude() }
        for provider in demand where wantsAutomaticUpdates(provider) {
            // A legacy status-line connection only authorizes passive file reads.
            if provider == .claude && lastChecks[provider] == nil { continue }
            if isDue(provider) { refresh(provider) }
        }
    }
    func stop() {
        visible.removeAll();details.removeAll()
        clock?.cancel();clock = nil
        for provider in Array(reads.keys) { cancelRead(provider) }
    }

    func connectCodex() { refresh(.codex) }

    func connectClaude() {
        guard claudeToken == nil, let exe = env.executable else { return }
        if let expected = env.captureDirectory, directory.standardizedFileURL.resolvingSymlinksInPath().path != expected.standardizedFileURL.resolvingSymlinksInPath().path {
            issues[.claude] = .writeFailed
            return
        }
        do {
            claudeToken = try AIQuotaClaudeBridge.install(in:env.claudeSettings, executable:exe, directory:directory,
                                                          retired: AIQuotaClaudeBridge.registeredRetiredHelpers())
            lastClaudeBytes = nil; issues[.claude] = nil
            sync()
        } catch { issues[.claude] = error as? AIQuotaError ?? .writeFailed }
    }

    private func readClaude() {
        let file = directory.appendingPathComponent(AIQuotaClaudeBridge.snapshotFile)
        guard let size = try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize, size <= 32768,
              let bytes = try? Data(contentsOf:file) else {
            lastClaudeBytes = nil
            if claudeFromStatusLine { snapshots[.claude] = nil; claudeFromStatusLine = false }
            return
        }
        guard bytes != lastClaudeBytes else { return }
        lastClaudeBytes = bytes
        guard let result = try? JSONDecoder().decode(AIQuotaSnapshot.self,from:bytes) else {
            snapshots[.claude] = nil;issues[.claude] = .invalid;return
        }
        snapshots[.claude] = result; claudeFromStatusLine = !result.windows.isEmpty
    }

    func setCursorSource(_ source: CursorQuotaSource) {
        if source != settings.cursorSource {
            var next = settings
            next.cursorSource = source
            next.liveReadings?[AIQuotaProvider.cursor.rawValue] = nil
            guard persist(next, for: .cursor) else { return }
            cancelRead(.cursor)
            snapshots[.cursor] = nil
            lastChecks[.cursor] = nil
            failures[.cursor] = nil
        }
        refresh(.cursor)
    }

    func refreshAntigravity() { refresh(.gemini) }

    /// Force a read for the refresh button; concurrent requests share the same task.
    func refresh(_ provider: AIQuotaProvider) {
        guard !isRefreshing(provider) else { return }
        let fetch: @Sendable () async throws -> AIQuotaSnapshot
        switch provider {
        case .codex:
            if !settings.codexEnabled {
                var next = settings
                next.codexEnabled = true
                guard persist(next, for: .codex) else { return }
            }
            let read = env.codex, path = settings.codexPath
            fetch = { try await read(path) }
        case .gemini: fetch = env.antigravity
        case .claude:
            fetch = env.claude
            permitsClaudeFallback = false
        case .cursor:
            guard let source = settings.cursorSource else { return }
            let readCursor = env.cursor
            fetch = { try await readCursor(source) }
        }

        pendingReads.insert(provider)
        issues[provider] = nil
        reads[provider] = Task { [weak self] in
            let result: Result<AIQuotaSnapshot, Error>
            do { result = .success(try await fetch()) } catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            let checked = env.now()
            lastChecks[provider] = checked
            switch result {
            case .success(let snapshot): accept(snapshot, for: provider, at: checked)
            case .failure(let error): fail(provider, with: error as? AIQuotaError ?? .unavailable, at: checked)
            }
            reads[provider] = nil
            pendingReads.remove(provider)
            sync()
        }
    }

    private func accept(_ snapshot: AIQuotaSnapshot, for provider: AIQuotaProvider, at checked: Date) {
        if provider == .claude { claudeFromStatusLine = false }
        failures[provider] = nil
        snapshots[provider] = snapshot
        var next = settings
        var cache = next.liveReadings ?? [:]
        cache[provider.rawValue] = CachedReading(snapshot: snapshot, checkedAt: checked)
        next.liveReadings = cache
        if provider == .claude { next.claudeNeedsSignIn = nil }
        _ = persist(next, for: provider)
    }

    private func fail(_ provider: AIQuotaProvider, with issue: AIQuotaError, at checked: Date) {
        // During a temporary outage keep the timestamped reading and retry
        // after 5, 10, 20, 40, then 60 minutes while the card is visible.
        let transient = issue == .timeout || issue == .unavailable
        let retry = transient ? min(3600, (failures[provider]?.retryDelay ?? 150) * 2) : nil
        let failure = FailedCheck(at: checked, issue: issue.rawValue, retryDelay: retry)
        failures[provider] = failure
        issues[provider] = issue
        var next = settings
        if issue == .signIn {
            snapshots[provider] = nil
            next.liveReadings?[provider.rawValue] = nil
            if provider == .claude {
                claudeFromStatusLine = false
                next.claudeNeedsSignIn = true
            }
            _ = persist(next, for: provider)
            return
        }
        if next.liveReadings?[provider.rawValue] != nil {
            next.liveReadings?[provider.rawValue]?.failure = failure
            _ = persist(next, for: provider)
        }
        if provider == .claude, claudeToken != nil, settings.claudeNeedsSignIn != true {
            permitsClaudeFallback = true
            lastClaudeBytes = nil
            readClaude()
        }
    }

    private func cancelRead(_ provider: AIQuotaProvider) {
        reads.removeValue(forKey: provider)?.cancel()
        pendingReads.remove(provider)
    }

    func disconnect(_ provider:AIQuotaProvider) {
        var next = settings;next.pins[pinKey(for: provider)] = nil
        switch provider {
        case .codex: next.codexEnabled = false;next.codexPath = nil
        case .gemini: break // Manually imported historical readings are independent of the live connection.
        case .cursor: next.cursorSource = nil
        case .claude:
            if let token = claudeToken {
                do { try AIQuotaClaudeBridge.remove(from:env.claudeSettings,directory:directory,token:token) }
                catch { issues[provider] = error as? AIQuotaError ?? .writeFailed;return }
            }
            next.claudeNeedsSignIn = nil
            permitsClaudeFallback = true
            claudeToken = nil;lastClaudeBytes = nil;claudeFromStatusLine = false
        }
        next.liveReadings?[provider.rawValue] = nil
        guard persist(next,for:provider) else { return }
        cancelRead(provider)
        lastChecks[provider] = nil
        failures[provider] = nil
        snapshots[provider] = nil;issues[provider] = nil;sync()
    }

    // Keep the old Gemini CLI model pin separate from Antigravity quota buckets.
    private func pinKey(for provider: AIQuotaProvider) -> String {
        if provider == .cursor, let source = settings.cursorSource { return "cursor." + source.rawValue }
        return provider == .gemini ? "antigravity" : provider.rawValue
    }

    func selected(_ provider:AIQuotaProvider) -> AIQuotaWindow? {
        guard let rows = snapshots[provider]?.windows else { return nil }
        return rows.first { $0.id == settings.pins[pinKey(for: provider)] } ?? rows.first
    }
    func pin(_ id:String, for provider:AIQuotaProvider) {
        guard snapshots[provider]?.windows.contains(where:{$0.id == id}) == true else { return }
        var next=settings;next.pins[pinKey(for: provider)]=id; _ = persist(next,for:provider)
    }

    func isExpired(_ window:AIQuotaWindow) -> Bool { window.reset.map { $0 <= env.now() } ?? false }
    func isStale(_ provider:AIQuotaProvider) -> Bool {
        guard let snapshot = snapshots[provider] else { return false }
        if issues[provider] != nil { return true }
        let age = env.now().timeIntervalSince(snapshot.updated)
        return age >= (refreshInterval(for: provider).timeInterval ?? 5 * 3600)
    }

    private func persist(_ next:Settings, for provider:AIQuotaProvider) -> Bool {
        do {
            guard savingAllowed else { throw AIQuotaError.writeFailed }
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let temporary = directory.appendingPathComponent(".quota-" + UUID().uuidString)
            defer { try? fm.removeItem(at: temporary) }
            let data = try JSONEncoder().encode(next)
            guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]),
                  rename(temporary.path, settingsFile.path) == 0 else { throw AIQuotaError.writeFailed }
            settings=next;revision &+= 1;return true
        } catch { issues[provider] = .writeFailed;return false }
    }
}
