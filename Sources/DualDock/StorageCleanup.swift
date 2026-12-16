import Darwin
import Foundation

enum StorageCleanupCategory: CaseIterable {
    case installers, reports

    var relativeDirectory: String {
        switch self {
        case .installers: return "Downloads"
        case .reports: return "Library/Logs/DiagnosticReports"
        }
    }

    func accepts(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return self == .installers ? ext == "pkg" : ["crash", "ips"].contains(ext)
    }
}

struct StorageCleanup {
    enum Failure: Error { case wrongFolder, unavailable }
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ value: stat) { device = value.st_dev; inode = value.st_ino }
    }
    struct Item: Equatable, Identifiable {
        let name: String
        let bytes: Int64
        fileprivate let identity: Identity
        fileprivate let modified: Date
        fileprivate let changed: Date
        var id: String { name }
    }
    struct Preview {
        let category: StorageCleanupCategory
        let folder: URL
        fileprivate let identity: Identity
        let items: [Item]
    }
    struct Result {
        var moved = 0
        var skipped = 0
    }

    // FileManager's home directory can be the app container under App Sandbox.
    // This path only identifies the expected folder. Access comes from the picker.
    static var accountHome: URL? {
        var info = passwd()
        var found: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: max(16384, Int(sysconf(_SC_GETPW_R_SIZE_MAX))))
        return buffer.withUnsafeMutableBufferPointer { bytes in
            guard getpwuid_r(getuid(), &info, bytes.baseAddress!, bytes.count, &found) == 0,
                  found != nil, let directory = info.pw_dir else { return nil }
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        }
    }

    private let home: URL?
    private let trash: (URL) throws -> Void

    init(home: URL? = accountHome, trash: @escaping (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) {
        self.home = home?.resolvingSymlinksInPath().standardizedFileURL
        self.trash = trash
    }

    private func directoryIdentity(_ url: URL, category: StorageCleanupCategory) throws -> Identity {
        guard url.isFileURL, let home,
              url.resolvingSymlinksInPath().standardizedFileURL.path ==
                home.appendingPathComponent(category.relativeDirectory).path else { throw Failure.wrongFolder }
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { throw Failure.unavailable }
        return Identity(status)
    }

    private func candidate(_ url: URL, category: StorageCleanupCategory, now: Date) -> Item? {
        guard category.accepts(url), !url.lastPathComponent.hasPrefix(".") else { return nil }
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == getuid(), status.st_nlink == 1 else { return nil }
        func date(_ t: timespec) -> Date {
            Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_nsec) / 1_000_000_000)
        }
        let modified = date(status.st_mtimespec)
        guard now.timeIntervalSince(modified) >= 30 * 86400 else { return nil }
        if category == .installers {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var opened = stat()
            var header = [UInt8](repeating: 0, count: 4)
            guard fstat(fd, &opened) == 0, Identity(opened) == Identity(status),
                  read(fd, &header, 4) == 4, header == Array("xar!".utf8) else { return nil }
        }
        return Item(name: url.lastPathComponent, bytes: status.st_size, identity: Identity(status),
                    modified: modified, changed: date(status.st_ctimespec))
    }

    func scan(folder: URL, category: StorageCleanupCategory, now: Date = .now) async throws -> Preview {
        try Task.checkCancellation()
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let identity = try directoryIdentity(folder, category: category)
        let contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                  options: .skipsHiddenFiles)
        var items: [Item] = []
        for url in contents {
            try Task.checkCancellation()
            if let item = candidate(url, category: category, now: now) { items.append(item) }
        }
        guard try directoryIdentity(folder, category: category) == identity else { throw Failure.unavailable }
        return Preview(category: category, folder: folder, identity: identity,
                       items: items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }

    func moveToTrash(_ preview: Preview, selected: Set<String>, now: Date = .now) async throws -> Result {
        try Task.checkCancellation()
        let scoped = preview.folder.startAccessingSecurityScopedResource()
        defer { if scoped { preview.folder.stopAccessingSecurityScopedResource() } }
        guard try directoryIdentity(preview.folder, category: preview.category) == preview.identity else { throw Failure.unavailable }
        var result = Result()
        let coordinator = NSFileCoordinator()
        for item in preview.items where selected.contains(item.id) {
            if Task.isCancelled { break }
            let url = preview.folder.appendingPathComponent(item.name)
            var error: NSError?
            var moved = false
            coordinator.coordinate(writingItemAt: url, options: .forMoving, error: &error) { coordinated in
                guard !Task.isCancelled, coordinated.standardizedFileURL == url.standardizedFileURL,
                      (try? directoryIdentity(preview.folder, category: preview.category)) == preview.identity,
                      candidate(coordinated, category: preview.category, now: now) == item else { return }
                do { try trash(coordinated); moved = true } catch { /* Count inaccessible files below. */ }
            }
            if moved { result.moved += 1 } else { result.skipped += 1 }
        }
        return result
    }
}
