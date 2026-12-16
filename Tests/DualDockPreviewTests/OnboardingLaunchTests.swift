import AppKit
import DualDockCore
import XCTest
@testable import DualDock

@MainActor
final class OnboardingLaunchTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testNewUserIsOfferedOnboardingOnceEvenIfTheyCloseBeforeFinishing() throws {
        let directory = try temporaryFolder()
        try TrialSettingsMigration.migrate(to: directory, candidates: [])
        XCTAssertTrue(LaunchPresentation.isNewInstallation(in: directory))
        XCTAssertEqual(LaunchPresentation(firstLaunch: true, settingsRequested: false, hasStartupIssue: false), .onboarding)
        let store = AppStore(directory: directory, runningAppsProvider: { [] },
            permissionsProvider: { (false, false) }, managesSystemDock: false, initialPinnedApps: { [] })
        defer { store.stopBackgroundServices() }
        // Created before the welcome window appears. Skip, close and Finish
        // therefore have identical behavior on subsequent ordinary launches.
        XCTAssertFalse(LaunchPresentation.isNewInstallation(in: directory))
        XCTAssertEqual(LaunchPresentation(firstLaunch: false, settingsRequested: false, hasStartupIssue: false), .background)
        XCTAssertFalse(store.accessibilityGranted)
        XCTAssertFalse(store.captureGranted)
        XCTAssertFalse(store.configuration.hideSystemDock)
    }

    func testPreviousReleaseAndImportedTrialKeepTheirConfiguration() throws {
        let root = try temporaryFolder()
        let old = root.appendingPathComponent("Trial")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false)
        let saved = try JSONEncoder().encode(DockConfiguration())
        try saved.write(to: old.appendingPathComponent("configuration.json"))
        XCTAssertFalse(LaunchPresentation.isNewInstallation(in: old))
        let release = root.appendingPathComponent("Release")
        try TrialSettingsMigration.migrate(to: release, candidates: [old], trialIsRunning: { false })
        XCTAssertFalse(LaunchPresentation.isNewInstallation(in: release))
        XCTAssertEqual(try Data(contentsOf: release.appendingPathComponent("configuration.json")), saved)
    }

    func testExplicitSettingsAndStartupIssuesHaveAnUnobstructedWindow() {
        for firstLaunch in [false, true] {
            XCTAssertEqual(LaunchPresentation(firstLaunch: firstLaunch, settingsRequested: true, hasStartupIssue: false), .settings)
            XCTAssertEqual(LaunchPresentation(firstLaunch: firstLaunch, settingsRequested: false, hasStartupIssue: true), .settings)
        }
    }
}
