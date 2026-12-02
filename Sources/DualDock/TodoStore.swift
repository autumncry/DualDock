import Combine
import Darwin
import Foundation

struct TodoItem: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    let day: String
    var parentID: UUID?
    var tagIDs: Set<UUID> = []
    var completedAt: Date?
    var completedDay: String?
    fileprivate var completionBatch: UUID?
}

struct TodoTag: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
}

struct TodoRow: Identifiable {
    let item: TodoItem
    let depth: Int
    let isContext: Bool
    var id: UUID { item.id }
}

/// A task keeps its recorded civil day when completed on a later day or in another time zone.
@MainActor
final class TodoStore: ObservableObject {
    private struct Document: Codable {
        var version = 1
        var items: [TodoItem] = []
        var tags: [TodoTag] = []
    }

    /// Preserve insertion order among siblings; build calendar and tree indexes once per edit.
    private struct Snapshot {
        let document: Document
        let offsets: [UUID: Int]
        let children: [UUID: [TodoItem]]
        let roots: [String: [TodoItem]]
        let completions: [String: [TodoItem]]
        let days: [String]
        let completedDays: Set<String>

        init(_ document: Document) {
            self.document = document
            offsets = Dictionary(uniqueKeysWithValues: document.items.enumerated().map { ($0.element.id, $0.offset) })
            var roots: [String: [TodoItem]] = [:]
            var children: [UUID: [TodoItem]] = [:]
            for item in document.items {
                if let parent = item.parentID { children[parent, default: []].append(item) }
                else { roots[item.day, default: []].append(item) }
            }
            self.roots = roots
            self.children = children
            self.days = roots.keys.sorted(by: >)
            var completions: [String: [TodoItem]] = [:]
            func collect(_ item: TodoItem) {
                if let day = item.completedDay { completions[day, default: []].append(item) }
                for child in children[item.id] ?? [] { collect(child) }
            }
            for day in days { (roots[day] ?? []).forEach(collect) }
            // Sorting is stable: an entire batch stays in its visible outline order.
            self.completions = completions.mapValues {
                $0.sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
            }
            self.completedDays = Set(completions.keys)
        }

        func item(_ id: UUID) -> TodoItem? {
            offsets[id].map { document.items[$0] }
        }

        func subtree(_ root: TodoItem) -> [TodoItem] {
            [root] + (children[root.id] ?? []).flatMap(subtree)
        }

        func ancestors(of item: TodoItem) -> [TodoItem] {
            guard let parentID = item.parentID, let parent = self.item(parentID) else { return [] }
            return [parent] + ancestors(of: parent)
        }
    }

    private let file: URL
    private let now: () -> Date
    private let timeZone: () -> TimeZone
    private var lastBytes: Data?
    @Published private var state = Snapshot(Document())
    @Published private(set) var saveIssue: LocalizedNotice?

    init(directory: URL, now: @escaping () -> Date = Date.init,
         timeZone: @escaping () -> TimeZone = { .autoupdatingCurrent }) {
        file = directory.appendingPathComponent("todo.json")
        self.now = now
        self.timeZone = timeZone
        do { _ = try reloadDisk() }
        catch { saveIssue = Self.readError }
    }

    var days: [String] { state.days }
    var completedDays: Set<String> { state.completedDays }
    var tags: [TodoTag] { state.document.tags }

    func item(_ id: UUID) -> TodoItem? { state.item(id) }

    func completed(on day: String) -> [TodoItem] {
        state.completions[day] ?? []
    }

    nonisolated static func dayKey(for date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let parts = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    nonisolated static func date(for dayKey: String, timeZone: TimeZone = .autoupdatingCurrent) -> Date? {
        guard dayKey.utf8.count == 10 else { return nil }
        let fields = dayKey.split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == 3, let year = Int(fields[0]), let month = Int(fields[1]), let day = Int(fields[2]) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        guard let result = cal.date(from: .init(year: year, month: month, day: day, hour: 12)),
              Self.dayKey(for: result, timeZone: timeZone) == dayKey else { return nil }
        return result
    }

    /// Filter by all selected tags. A nonmatching ancestor is included only to locate matching children.
    func rows(on day: String, includeCompleted: Bool, tagIDs: Set<UUID> = []) -> [TodoRow] {
        func visible(_ item: TodoItem, depth: Int) -> [TodoRow] {
            guard includeCompleted || item.completedAt == nil else { return [] }
            let descendants = (state.children[item.id] ?? []).flatMap { visible($0, depth: depth + 1) }
            let matches = tagIDs.isSubset(of: item.tagIDs)
            guard matches || !descendants.isEmpty else { return [] }
            return [TodoRow(item: item, depth: depth, isContext: !matches)] + descendants
        }
        return (state.roots[day] ?? []).flatMap { visible($0, depth: 0) }
    }

    @discardableResult
    func add(_ title: String, day: String, after sibling: UUID? = nil, tagIDs: Set<UUID> = []) -> UUID? {
        guard Self.date(for: day) != nil else { return nil }
        if let sibling {
            guard let peer = item(sibling), peer.day == day else { return nil }
            return insert(title, day: day, parent: peer.parentID, after: sibling, tagIDs: tagIDs)
        }
        return insert(title, day: day, parent: nil, after: nil, tagIDs: tagIDs)
    }

    @discardableResult
    func addChild(_ title: String, to parentID: UUID, tagIDs: Set<UUID> = []) -> UUID? {
        guard let parent = item(parentID), state.ancestors(of: parent).count < 2 else { return nil }
        return insert(title, day: parent.day, parent: parentID, after: nil, tagIDs: tagIDs)
    }

    private func insert(_ title: String, day: String, parent: UUID?, after sibling: UUID?, tagIDs: Set<UUID>) -> UUID? {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, tagIDs.isSubset(of: Set(tags.map(\.id))),
              parent.flatMap(item)?.completedAt == nil else { return nil }
        let entry = TodoItem(id: UUID(), title: clean, day: day, parentID: parent, tagIDs: tagIDs)
        let index = sibling.flatMap { state.offsets[$0] }.map { $0 + 1 } ?? state.document.items.count
        return edit { $0.items.insert(entry, at: index) } ? entry.id : nil
    }

    @discardableResult func rename(_ id: UUID, to title: String) -> Bool {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let index = state.offsets[id] else { return false }
        return edit { $0.items[index].title = clean }
    }

    private func indentParent(of id: UUID) -> UUID? {
        guard let entry = item(id), entry.completedAt == nil else { return nil }
        let subtree = state.subtree(entry)
        guard subtree.allSatisfy({ state.ancestors(of: $0).count < 2 }) else { return nil }
        let peers = entry.parentID.flatMap { state.children[$0] } ?? state.roots[entry.day] ?? []
        guard let index = peers.firstIndex(where: { $0.id == id }) else { return nil }
        return peers[..<index].last(where: { $0.completedAt == nil })?.id
    }

    func canIndent(_ id: UUID) -> Bool { indentParent(of: id) != nil }

    @discardableResult func indent(_ id: UUID) -> Bool {
        guard let parent = indentParent(of: id), let index = state.offsets[id] else { return false }
        return edit {
            var entry = $0.items.remove(at: index)
            entry.parentID = parent
            $0.items.append(entry)
        }
    }

    func canOutdent(_ id: UUID) -> Bool {
        guard let entry = item(id) else { return false }
        return entry.completedAt == nil && entry.parentID != nil
    }

    @discardableResult func outdent(_ id: UUID) -> Bool {
        guard canOutdent(id), let index = state.offsets[id], let parentID = item(id)?.parentID,
              let parent = item(parentID) else { return false }
        return edit { doc in
            var entry = doc.items.remove(at: index)
            entry.parentID = parent.parentID
            let parentOffset = doc.items.firstIndex { $0.id == parentID }!
            doc.items.insert(entry, at: parentOffset + 1)
        }
    }

    @discardableResult func complete(_ id: UUID) -> Bool {
        guard let entry = item(id), entry.completedAt == nil else { return false }
        let date = now(), batch = UUID()
        let day = Self.dayKey(for: date, timeZone: timeZone())
        let indices = state.subtree(entry).filter { $0.completedAt == nil }.compactMap { state.offsets[$0.id] }
        return edit { doc in
            for i in indices {
                doc.items[i].completedAt = date
                doc.items[i].completedDay = day
                doc.items[i].completionBatch = batch
            }
        }
    }

    /// Restoring a group reopens only descendants completed with it. Restoring an individual
    /// child also reopens its ancestor path so the task remains reachable in the active tree.
    @discardableResult func restore(_ id: UUID) -> Bool {
        guard let entry = item(id), let batch = entry.completionBatch else { return false }
        let affected = state.subtree(entry).filter { $0.completionBatch == batch } + state.ancestors(of: entry)
        let indices = affected.compactMap { state.offsets[$0.id] }
        return edit { doc in
            for i in indices {
                doc.items[i].completedAt = nil
                doc.items[i].completedDay = nil
                doc.items[i].completionBatch = nil
            }
        }
    }

    private nonisolated static func tagKey(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    @discardableResult func createTag(_ name: String) -> UUID? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let key = Self.tagKey(clean)
        if let found = tags.first(where: { Self.tagKey($0.name) == key }) { return found.id }
        let tag = TodoTag(id: UUID(), name: clean)
        return edit { $0.tags.append(tag) } ? tag.id : nil
    }

    @discardableResult func renameTag(_ id: UUID, to name: String) -> Bool {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let index = tags.firstIndex(where: { $0.id == id }) else { return false }
        if tags.contains(where: { $0.id != id && Self.tagKey($0.name) == Self.tagKey(clean) }) {
            saveIssue = LocalizedNotice("已有同名标签。", "A tag with this name already exists.")
            return false
        }
        return edit { $0.tags[index].name = clean }
    }

    @discardableResult func deleteTag(_ id: UUID) -> Bool {
        guard tags.contains(where: { $0.id == id }) else { return false }
        return edit { doc in
            doc.tags.removeAll { $0.id == id }
            for i in doc.items.indices { doc.items[i].tagIDs.remove(id) }
        }
    }

    @discardableResult func toggleTag(_ tagID: UUID, on itemID: UUID) -> Bool {
        guard tags.contains(where: { $0.id == tagID }), let index = state.offsets[itemID] else { return false }
        return edit { doc in
            if !doc.items[index].tagIDs.insert(tagID).inserted { doc.items[index].tagIDs.remove(tagID) }
        }
    }

    private static let readError = LocalizedNotice("无法读取待办，已保留原文件。", "Could not read ToDo. The original file has been kept.")

    /// A malformed or newer document is retained. Never silently adopt an empty library over it.
    @discardableResult private func reloadDisk() throws -> Bool {
        let bytes: Data?
        do { bytes = try Data(contentsOf: file) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { bytes = nil }
        guard bytes != lastBytes else { return false }
        let doc = try bytes.map { try JSONDecoder().decode(Document.self, from: $0) } ?? Document()
        guard Self.isValid(doc) else { throw CocoaError(.fileReadCorruptFile) }
        state = Snapshot(doc)
        lastBytes = bytes
        return true
    }

    private static func isValid(_ doc: Document) -> Bool {
        let items = Set(doc.items.map(\.id)), tags = Set(doc.tags.map(\.id))
        guard doc.version == 1, items.count == doc.items.count, tags.count == doc.tags.count,
              Set(doc.tags.map { tagKey($0.name) }).count == tags.count,
              doc.tags.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return false }
        // Validate references and a maximum of two ancestors before constructing any recursive view.
        let lookup = Dictionary(uniqueKeysWithValues: doc.items.map { ($0.id, $0) })
        let dates = Set(doc.items.map(\.day) + doc.items.compactMap(\.completedDay))
        guard dates.allSatisfy({ date(for: $0, timeZone: .gmt) != nil }) else { return false }
        return doc.items.allSatisfy { entry in
            guard !entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  entry.tagIDs.isSubset(of: tags),
                  (entry.completedAt == nil) == (entry.completedDay == nil),
                  (entry.completedAt == nil) == (entry.completionBatch == nil) else { return false }
            var next = entry.parentID
            for _ in 0..<2 {
                guard let id = next else { return true }
                guard let parent = lookup[id], parent.day == entry.day,
                      entry.completedAt != nil || parent.completedAt == nil else { return false }
                next = parent.parentID
            }
            return next == nil
        }
    }

    private func edit(_ change: (inout Document) -> Void) -> Bool {
        do {
            let directory = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let lock = Darwin.open(directory.appendingPathComponent(".todo.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
            guard lock >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { Darwin.close(lock) }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                saveIssue = LocalizedNotice("待办正在保存，请重试。", "ToDo is being saved. Please retry.")
                return false
            }
            defer { flock(lock, LOCK_UN) }
            do {
                if try reloadDisk() {
                    saveIssue = LocalizedNotice("待办已在其他位置更新，请重试。", "ToDo changed elsewhere. Please retry using the latest list.")
                    return false
                }
            } catch {
                saveIssue = Self.readError
                return false
            }
            var doc = state.document
            change(&doc)
            let bytes = try JSONEncoder().encode(doc)
            let temporary = directory.appendingPathComponent(".todo-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard FileManager.default.createFile(atPath: temporary.path, contents: bytes, attributes: [.posixPermissions: 0o600]),
                  Darwin.rename(temporary.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            lastBytes = bytes
            state = Snapshot(doc)
            saveIssue = nil
            return true
        } catch {
            saveIssue = LocalizedNotice("待办未能保存，请检查配置目录的写入权限。", "Could not save ToDo. Check write access to the configuration folder.")
            return false
        }
    }
}
