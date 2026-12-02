import XCTest
@testable import DualDock

@MainActor
final class TodoStoreTests: XCTestCase {
    private let monday = "2026-11-30"
    private let tuesday = "2026-12-01"
    private let wednesday = "2026-12-02"

    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testOutlineMovesWholeSubtreesAndLimitsTheDeepestDescendant() throws {
        let dir = try directory()
        let store = TodoStore(directory: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("todo.json").path))
        let a = try XCTUnwrap(store.add(" A ", day: monday))
        let b = try XCTUnwrap(store.add("B", day: monday))
        let c = try XCTUnwrap(store.addChild("C", to: b))
        let d = try XCTUnwrap(store.add("D", day: monday))
        XCTAssertTrue(store.indent(b))
        XCTAssertEqual(store.rows(on: monday, includeCompleted: false).map(\.depth), [0, 1, 2, 0])
        XCTAssertNil(store.addChild("Fourth level", to: c))
        XCTAssertFalse(store.canIndent(a))
        XCTAssertTrue(store.outdent(c))
        XCTAssertEqual(store.item(c)?.parentID, a)
        XCTAssertTrue(store.outdent(b))
        XCTAssertEqual(store.rows(on: monday, includeCompleted: true).map(\.id), [a, c, b, d])
        XCTAssertTrue(store.indent(b))
        let leaf = try XCTUnwrap(store.addChild("Leaf", to: b))
        XCTAssertFalse(store.canIndent(b), "A subtree's deepest child would reach a fourth level")
        XCTAssertFalse(store.indent(b))
        XCTAssertTrue(store.outdent(b))
        XCTAssertEqual(store.item(leaf)?.parentID, b)
        let inserted = try XCTUnwrap(store.add("Next", day: monday, after: b))
        XCTAssertNil(store.add("Wrong day", day: tuesday, after: b))
        XCTAssertFalse(store.rename(b, to: " \n "))
        XCTAssertTrue(store.rename(b, to: "Revised"))
        let restored = TodoStore(directory: dir)
        XCTAssertEqual(restored.rows(on: monday, includeCompleted: false).map(\.id), [a, c, b, leaf, inserted, d])
        XCTAssertEqual(restored.item(a)?.title, "A")
        XCTAssertEqual(restored.item(b)?.title, "Revised")
        XCTAssertNil(store.saveIssue)
        XCTAssertTrue(restored.complete(a))
        XCTAssertEqual(restored.completed(on: try XCTUnwrap(restored.item(a)?.completedDay)).map(\.id), [a, c])
    }

    func testCascadesAcrossDatesAndKeepsIndependentCompletionsWhenRestoring() throws {
        let local = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let dir = try directory()
        var now = try XCTUnwrap(TodoStore.date(for: tuesday, timeZone: local))
        let store = TodoStore(directory: dir, now: { now }, timeZone: { local })
        let parent = try XCTUnwrap(store.add("Project", day: monday))
        let earlier = try XCTUnwrap(store.addChild("Done yesterday", to: parent))
        let child = try XCTUnwrap(store.addChild("Today", to: parent))
        let leaf = try XCTUnwrap(store.addChild("Another detail", to: child))
        XCTAssertTrue(store.complete(earlier))
        now = try XCTUnwrap(TodoStore.date(for: wednesday, timeZone: local))
        XCTAssertTrue(store.complete(parent))
        XCTAssertFalse(store.complete(child))
        XCTAssertEqual(store.days, [monday])
        XCTAssertTrue(store.rows(on: monday, includeCompleted: false).isEmpty)
        XCTAssertNil(store.addChild("No open descendant of a completed parent", to: child))
        XCTAssertEqual(store.completed(on: tuesday).map(\.id), [earlier])
        XCTAssertEqual(Set(store.completed(on: wednesday).map(\.id)), [parent, child, leaf])

        let restored = TodoStore(directory: dir, now: { now }, timeZone: { local })
        XCTAssertEqual(restored.completedDays, [tuesday, wednesday])
        XCTAssertTrue(restored.restore(parent))
        XCTAssertEqual(restored.completedDays, [tuesday])
        XCTAssertEqual(restored.rows(on: monday, includeCompleted: false).map(\.id), [parent, child, leaf])
        XCTAssertTrue(restored.complete(parent))
        XCTAssertTrue(restored.restore(leaf))
        XCTAssertNil(restored.item(parent)?.completedAt)
        XCTAssertNil(restored.item(child)?.completedAt)
        XCTAssertNotNil(restored.item(earlier)?.completedAt)
    }

    func testTagsSearchAllTermsWithinDateAndPreserveUnmatchedAncestors() throws {
        let dir = try directory()
        let store = TodoStore(directory: dir)
        let team = try XCTUnwrap(store.createTag(" Work "))
        let client = try XCTUnwrap(store.createTag("项目 A"))
        XCTAssertEqual(store.createTag("ｗＯＲＫ"), team)
        let parent = try XCTUnwrap(store.add("Plan", day: tuesday))
        let one = try XCTUnwrap(store.addChild("Outline", to: parent, tagIDs: [team]))
        let two = try XCTUnwrap(store.addChild("Review", to: parent, tagIDs: [team, client]))
        let other = try XCTUnwrap(store.add("Next day", day: wednesday, tagIDs: [team, client]))
        XCTAssertTrue(store.toggleTag(client, on: one))
        XCTAssertTrue(store.toggleTag(client, on: one))
        let filtered = store.rows(on: tuesday, includeCompleted: false, tagIDs: [team,client])
        XCTAssertEqual(filtered.map(\.id), [parent, two])
        XCTAssertEqual(filtered.map(\.isContext), [true, false])
        XCTAssertEqual(filtered.map(\.depth), [0, 1])
        XCTAssertEqual(store.rows(on: wednesday, includeCompleted: true, tagIDs: [team, client]).map(\.id), [other])
        XCTAssertFalse(store.renameTag(client, to: "Work"))
        XCTAssertTrue(store.renameTag(team, to: "Studio"))
        XCTAssertTrue(store.complete(parent), "Completion also includes descendants hidden by the filter")
        XCTAssertNotNil(store.item(one)?.completedAt)
        XCTAssertTrue(store.deleteTag(client))
        XCTAssertEqual(Set(store.rows(on: tuesday, includeCompleted: true).map(\.id)), [parent, one, two])
        XCTAssertEqual(store.item(other)?.tagIDs, [team])
        XCTAssertEqual(TodoStore(directory: dir).tags.map(\.name), ["Studio"])
    }

    func testProtectsUnreadableDataAndDoesNotOverwriteAnotherWriter() throws {
        let dir = try directory()
        let file = dir.appendingPathComponent("todo.json")
        let a = TodoStore(directory: dir)
        let b = TodoStore(directory: dir)
        let first = try XCTUnwrap(a.add("First", day: tuesday))
        XCTAssertNil(b.add("Stale", day: tuesday))
        XCTAssertEqual(b.item(first)?.title, "First")
        let second = try XCTUnwrap(b.add("Second", day: tuesday))
        XCTAssertEqual(TodoStore(directory: dir).rows(on: tuesday, includeCompleted: true).map(\.id), [first, second])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        for bad in ["broken", #"{"version":99,"tags":[],"items":[]}"#] {
            try Data(bad.utf8).write(to: file, options: .atomic)
            let damaged = TodoStore(directory: dir)
            XCTAssertNotNil(damaged.saveIssue)
            XCTAssertNil(damaged.add("Must not overwrite", day: tuesday))
            XCTAssertEqual(try String(contentsOf: file), bad)
        }
    }

    func testLocalDayKeysValidateDatesAndKeepCivilTimeAcrossZones() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T23:00:00Z"))
        XCTAssertEqual(TodoStore.dayKey(for: instant, timeZone: zone), monday)
        XCTAssertEqual(TodoStore.dayKey(for: instant, timeZone: shanghai), tuesday)
        for key in ["2024-02-29", "2026-03-08", "2026-11-01"] {
            let date = try XCTUnwrap(TodoStore.date(for: key, timeZone: zone))
            XCTAssertEqual(TodoStore.dayKey(for: date, timeZone: zone), key)
        }
        for key in ["2026-02-29", "2026-12-40", "2026-1-012", ""] { XCTAssertNil(TodoStore.date(for: key)) }
    }
}
