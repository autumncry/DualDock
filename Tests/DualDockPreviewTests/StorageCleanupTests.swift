import Foundation
import XCTest
@testable import DualDock

final class StorageCleanupTests: XCTestCase {
    private let fm = FileManager.default
    private var home: URL!
    private var downloads: URL!
    private var reports: URL!
    private var bin: URL!
    private let old = Date(timeIntervalSinceNow: -35 * 86400)

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        downloads = home.appendingPathComponent("Downloads")
        reports = home.appendingPathComponent("Library/Logs/DiagnosticReports")
        bin = home.appendingPathComponent("fixture-trash")
        for url in [downloads!, reports!, bin!] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws { try fm.removeItem(at: home) }

    private func service() -> StorageCleanup {
        StorageCleanup(home: home) { [bin = bin!] file in
            try FileManager.default.moveItem(at: file, to: bin.appendingPathComponent(file.lastPathComponent))
        }
    }

    @discardableResult
    private func file(_ name: String, in folder: URL, data: String = "xar!fixture", recent: Bool = false) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(data.utf8).write(to: url)
        if !recent { try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }
        return url
    }

    func testOnlyOldTopLevelEligibleRegularFilesArePreviewedAndSelected() async throws {
        let expected = try file("first.pkg", in: downloads)
        let other = try file("another.PKG", in: downloads)
        _ = try file("disk.dmg", in: downloads)
        _ = try file("other.pkg", in: downloads, data: "user data")
        _ = try file(".hidden.pkg", in: downloads)
        _ = try file("today.pkg", in: downloads, recent: true)
        let folder = downloads.appendingPathComponent("Nested.pkg")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try file("nested.pkg", in: folder)
        try fm.createSymbolicLink(at: downloads.appendingPathComponent("aliased.pkg"), withDestinationURL: expected)
        let linked = try file("linked.pkg", in: downloads)
        try fm.linkItem(at: linked, to: downloads.appendingPathComponent("hardlink.pkg"))
        let service = service()
        let preview = try await service.scan(folder: downloads, category: .installers)
        XCTAssertEqual(Set(preview.items.map(\.name)), ["first.pkg", "another.PKG"])
        XCTAssertEqual(preview.items.map(\.bytes).reduce(0,+), 22)
        let result = try await service.moveToTrash(preview, selected: ["first.pkg", "../never"])
        XCTAssertEqual(result.moved, 1)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertFalse(fm.fileExists(atPath: expected.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        XCTAssertTrue(fm.fileExists(atPath: bin.appendingPathComponent("first.pkg").path))
    }

    func testRequiresExactScopeAndRejectsSymlinkedReportFolder() async throws {
        let service = service()
        do {
            _ = try await service.scan(folder: reports, category: .installers)
            XCTFail("Wrong scope accepted")
        } catch StorageCleanup.Failure.wrongFolder {}
        try fm.removeItem(at: reports)
        try fm.createSymbolicLink(at: reports, withDestinationURL: downloads)
        do {
            _ = try await service.scan(folder: reports, category: .reports)
            XCTFail("Linked folder accepted")
        } catch StorageCleanup.Failure.wrongFolder {}
    }

    func testChangedOrReplacedReportsAreSkippedWithoutBlockingOtherFiles() async throws {
        let orig = try file("crash.ips", in: reports)
        let swapped = try file("swapped.ips", in: reports)
        let absent = try file("gone.ips", in: reports)
        let edited = try file("edited.crash", in: reports)
        _ = try file("fresh.crash", in: reports, recent: true)
        _ = try file("ignored.log", in: reports)
        let outside = try file("retained.ips", in: home)
        let service = service()
        let preview = try await service.scan(folder: reports, category: .reports)
        XCTAssertEqual(preview.items.count, 4)
        try fm.removeItem(at: absent)
        try fm.removeItem(at: swapped)
        try fm.createSymbolicLink(at: swapped, withDestinationURL: outside)
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: edited.path)
        let result = try await service.moveToTrash(preview, selected: Set(preview.items.map(\.id)))
        XCTAssertEqual(result.moved, 1)
        XCTAssertEqual(result.skipped, 3)
        XCTAssertTrue(fm.fileExists(atPath: outside.path))
        XCTAssertFalse(fm.fileExists(atPath: orig.path))
    }

    func testFolderReplacementAndCancelledScanLeaveFilesUntouched() async throws {
        let service = service()
        _ = try file("one.pkg", in: downloads)
        let preview = try await service.scan(folder: downloads, category: .installers)
        try fm.moveItem(at: downloads, to: home.appendingPathComponent("previous"))
        try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
        let replacement = try file("one.pkg", in: downloads)
        do {
            _ = try await service.moveToTrash(preview, selected: ["one.pkg"])
            XCTFail("Replaced folder accepted")
        } catch StorageCleanup.Failure.unavailable {}
        do {
            _ = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await service.scan(folder: downloads, category: .installers)
            }.value
            XCTFail("Cancelled scan accepted")
        } catch is CancellationError {}
        XCTAssertTrue(fm.fileExists(atPath: replacement.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: bin.path), [])
    }
}
