import XCTest
@testable import DualDock

@MainActor
final class AIQuotaRefreshPolicyTests: XCTestCase {
    private actor Client {
        var calls = 0
        var error: AIQuotaError?
        let snapshot: AIQuotaSnapshot

        init(at date: Date, resetsAfter: TimeInterval?) {
            let limit = AIQuotaWindow(id: "period", label: "Weekly", remainingPercent: 72,
                                      reset: resetsAfter.map { date.addingTimeInterval($0) })
            snapshot = AIQuotaSnapshot(windows: [limit], updated: date)
        }

        func fail(with error: AIQuotaError?) { self.error = error }

        func read() throws -> AIQuotaSnapshot {
            calls += 1
            if let error { throw error }
            return snapshot
        }
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let client: Client

        init(resetsAfter: TimeInterval? = nil) {
            client = Client(at: now, resetsAfter: resetsAfter)
        }

        @MainActor func service() -> AIQuotaService {
            let client = client
            return AIQuotaService(directory: directory, environment: .init(
                codex: { _ in try await client.read() }, now: { self.now },
                claudeSettings: directory.appendingPathComponent("unused.json"), executable: nil,
                antigravity: { try await client.read() }))
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    private func check(_ client: Client, calls expected: Int, _ service: AIQuotaService,
                       file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 where service.antigravityBusy { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(service.antigravityBusy, file: file, line: line)
        let actual = await client.calls
        XCTAssertEqual(actual, expected, file: file, line: line)
    }

    func testFiveHourCacheCoalescesDisplaysAndSurvivesRestartUntilDue() async throws {
        let f = Fixture()
        let first = f.service()
        XCTAssertEqual(first.refreshInterval(for: .gemini), .fiveHours)
        first.setVisible([.gemini], on: "a")
        try await check(f.client, calls: 0, first)
        first.openCard(.gemini)
        first.openCard(.gemini)
        try await check(f.client, calls: 1, first)
        first.stop()

        let service = f.service()
        defer { service.stop() }
        XCTAssertEqual(service.selected(.gemini)?.remainingPercent, 72)
        f.now.addTimeInterval(5 * 3600 - 1)
        service.setVisible([.gemini], on: "a")
        service.openCard(.gemini)
        XCTAssertFalse(service.isStale(.gemini))
        try await check(f.client, calls: 1, service)
        f.now.addTimeInterval(1)
        service.setVisible([.gemini], on: "b")
        service.openCard(.gemini)
        try await check(f.client, calls: 2, service)
        service.refresh(.gemini)
        try await check(f.client, calls: 3, service)
    }

    func testResetRefreshesOnceAndManualModeNeverPolls() async throws {
        let f = Fixture(resetsAfter: 90)
        let service = f.service()
        defer { service.stop() }
        service.openCard(.gemini)
        try await check(f.client, calls: 1, service)
        f.now.addTimeInterval(90)
        service.setVisible([.gemini], on: "a")
        try await check(f.client, calls: 2, service)
        service.setVisible([.gemini], on: "b")
        service.openCard(.gemini)
        try await check(f.client, calls: 2, service)
        XCTAssertTrue(service.isExpired(try XCTUnwrap(service.selected(.gemini))))

        service.setRefreshInterval(.manual, for: .gemini)
        XCTAssertEqual(service.refreshInterval(for: .codex), .fiveHours)
        f.now.addTimeInterval(24 * 3600)
        let restored = f.service()
        defer { restored.stop() }
        XCTAssertEqual(restored.refreshInterval(for: .gemini), .manual)
        restored.setVisible([.gemini], on: "a")
        restored.openCard(.gemini)
        try await check(f.client, calls: 2, restored)
        restored.refresh(.gemini)
        try await check(f.client, calls: 3, restored)
        restored.setRefreshInterval(.hourly, for: .gemini)
        f.now.addTimeInterval(3600)
        restored.setVisible([.gemini], on: "b")
        try await check(f.client, calls: 4, restored)
    }

    func testTransientFailureRetainsLastReadingButSignOutAndDisconnectClearIt() async throws {
        let f = Fixture()
        let first = f.service()
        first.setRefreshInterval(.manual, for: .gemini)
        first.openCard(.gemini)
        try await check(f.client, calls: 1, first)
        await f.client.fail(with: .timeout)
        first.refresh(.gemini)
        try await check(f.client, calls: 2, first)
        XCTAssertEqual(first.issues[.gemini], .timeout)
        XCTAssertTrue(first.isStale(.gemini))
        XCTAssertEqual(first.selected(.gemini)?.remainingPercent, 72)
        first.stop()

        let service = f.service()
        defer { service.stop() }
        XCTAssertTrue(service.isStale(.gemini))
        service.openCard(.gemini)
        try await check(f.client, calls: 2, service)
        await f.client.fail(with: .signIn)
        service.refresh(.gemini)
        try await check(f.client, calls: 3, service)
        XCTAssertNil(service.selected(.gemini))
        XCTAssertNil(f.service().selected(.gemini))
        await f.client.fail(with: nil)
        service.refresh(.gemini)
        try await check(f.client, calls: 4, service)
        service.disconnect(.gemini)
        XCTAssertNil(service.selected(.gemini))
        XCTAssertNil(f.service().selected(.gemini))
    }

    func testTransientReadsBackOffAcrossOpeningAndRestartThenResumeNormalCadence() async throws {
        let f = Fixture()
        let first = f.service()
        first.openCard(.gemini)
        try await check(f.client, calls: 1, first)
        await f.client.fail(with: .unavailable)
        first.refresh(.gemini)
        try await check(f.client, calls: 2, first)
        first.stop()
        let service = f.service()
        defer { service.stop() }
        f.now.addTimeInterval(299)
        service.setVisible([.gemini], on: "a")
        service.openCard(.gemini)
        try await check(f.client, calls: 2, service)
        f.now.addTimeInterval(1)
        service.setVisible([.gemini], on: "b")
        try await check(f.client, calls: 3, service)
        f.now.addTimeInterval(599)
        service.openCard(.gemini)
        try await check(f.client, calls: 3, service)
        await f.client.fail(with: nil)
        f.now.addTimeInterval(1)
        service.setVisible([.gemini], on: "c")
        try await check(f.client, calls: 4, service)
        XCTAssertNil(service.issues[.gemini])
        f.now.addTimeInterval(3600)
        service.openCard(.gemini)
        try await check(f.client, calls: 4, service)
    }

    func testManualClaudeAlsoPausesLegacyStatusLineReadsUntilExplicitRefresh() async throws {
        let f = Fixture()
        let token = try AIQuotaClaudeBridge.install(in: f.directory.appendingPathComponent("unused.json"),
            executable: f.directory.appendingPathComponent("test-helper"), directory: f.directory)
        let status = Data(#"{"rate_limits":{"five_hour":{"used_percentage":12}}}"#.utf8)
        try AIQuotaClaudeBridge.capture(bytes: status, directory: f.directory, token: token, now: f.now)
        let service = f.service()
        defer { service.stop() }
        service.setRefreshInterval(.manual, for: .claude)
        service.setVisible([.claude], on: "a")
        XCTAssertNil(service.selected(.claude))
        service.setRefreshInterval(.hourly, for: .claude)
        XCTAssertTrue(service.claudeFromStatusLine)
        XCTAssertEqual(service.selected(.claude)?.remainingPercent, 88)
        XCTAssertFalse(service.isRefreshing(.claude))

        service.setRefreshInterval(.manual, for: .claude)
        f.now.addTimeInterval(60)
        let next = Data(#"{"rate_limits":{"five_hour":{"used_percentage":32}}}"#.utf8)
        try AIQuotaClaudeBridge.capture(bytes: next, directory: f.directory, token: token, now: f.now)
        service.openCard(.gemini)
        try await check(f.client, calls: 1, service)
        service.setVisible([.claude, .gemini], on: "b")
        service.openCard(.claude)
        XCTAssertFalse(service.isRefreshing(.claude))
        XCTAssertEqual(service.selected(.claude)?.remainingPercent, 88)
        service.refresh(.claude)
        for _ in 0..<200 where service.isRefreshing(.claude) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(service.claudeFromStatusLine)
        XCTAssertEqual(service.selected(.claude)?.remainingPercent, 68)
    }
}
