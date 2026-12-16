import AppKit
import SwiftUI

extension StorageCleanupCategory {
    func title(_ language: AppLanguage) -> String {
        switch self {
        case .installers: return language("旧安装包", "Old installers")
        case .reports: return language("旧诊断报告", "Old diagnostic reports")
        }
    }
    func detail(_ language: AppLanguage) -> String {
        switch self {
        case .installers:
            return language("仅扫描「下载」文件夹顶层、至少 30 天未修改的 .pkg 安装包。子文件夹和磁盘映像会跳过。",
                            "Scan flat .pkg installers last modified at least 30 days ago in Downloads. Subfolders and disk images are skipped.")
        case .reports:
            return language("仅扫描当前用户 DiagnosticReports 文件夹顶层、至少 30 天未修改的 .ips 和 .crash 报告。",
                            "Scan .ips and .crash reports last modified at least 30 days ago, directly inside your DiagnosticReports folder.")
        }
    }
}

/// Keep the picker and the review independent of the auto-hiding shelf.
@MainActor
final class StorageCleanupWindow: NSObject, NSWindowDelegate {
    static let shared = StorageCleanupWindow()
    private var window: NSWindow?
    private(set) var session: StorageCleanupSession?

    func show(_ language: AppLanguage) {
        if let window { NSApp.activate(); window.makeKeyAndOrderFront(nil); return }
        let session = StorageCleanupSession()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 548, height: 478),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = language("磁盘清理", "Disk Cleanup")
        window.contentMinSize = NSSize(width: 500, height: 450)
        let host = NSHostingController(rootView: StorageCleanupView(session: session,
            language: language, chooseFolder: { [weak window] in
                guard let window else { return }
                let panel = NSOpenPanel()
                let category = session.category
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.canCreateDirectories = false
                panel.directoryURL = StorageCleanup.accountHome?.appendingPathComponent(category.relativeDirectory)
                panel.message = category.detail(language)
                panel.prompt = language("扫描此文件夹", "Scan This Folder")
                panel.beginSheetModal(for: window) { response in
                    guard response == .OK, let url = panel.url, category == session.category else { return }
                    session.scan(url, language: language)
                }
            }))
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(NSSize(width: 548, height: 478))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.session = session
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        session?.stop()
        session = nil
        window = nil
    }
}

@MainActor
final class StorageCleanupSession: ObservableObject {
    @Published private(set) var category: StorageCleanupCategory = .installers
    @Published private(set) var preview: StorageCleanup.Preview?
    @Published var selected: Set<String> = []
    @Published private(set) var message: String?
    @Published private(set) var busy = false
    private var work: Task<Void, Never>?
    private let service: StorageCleanup

    init(service: StorageCleanup = StorageCleanup()) { self.service = service }

    func choose(_ next: StorageCleanupCategory) {
        guard !busy, category != next else { return }
        category = next
        preview = nil
        selected = []
        message = nil
    }

    func scan(_ folder: URL, language: AppLanguage) {
        guard !busy else { return }
        busy = true
        preview = nil
        selected = []
        message = nil
        work = Task {
            do {
                let scan = try await service.scan(folder: folder, category: category)
                guard !Task.isCancelled else { return }
                preview = scan
                selected = Set(scan.items.map(\.id))
                if scan.items.isEmpty { message = language("没有符合条件的文件。", "No matching files.") }
            } catch StorageCleanup.Failure.wrongFolder {
                message = language("请选择上方列出的文件夹。", "Choose the folder shown above.")
            } catch {
                message = language("无法读取该文件夹。请检查位置和访问权限。", "Couldn’t read this folder. Check its location and access.")
            }
            busy = false
        }
    }

    func move(_ language: AppLanguage) {
        guard !busy, let preview, !selected.isEmpty else { return }
        let selection = selected
        busy = true
        message = nil
        work = Task {
            do {
                let result = try await service.moveToTrash(preview, selected: selection)
                guard !Task.isCancelled else { return }
                message = language("已移入废纸篓 \(result.moved) 项。", "Moved to Trash: \(result.moved).")
                if result.skipped > 0 {
                    message = (message ?? "") + language(" 已跳过 \(result.skipped) 个有变化或无法移动的文件。",
                        " Skipped \(result.skipped) changed or inaccessible files.")
                }
            } catch {
                message = language("文件夹已变更或无法访问，请重新扫描。", "The folder changed or became inaccessible. Scan it again.")
            }
            self.preview = nil
            selected = []
            busy = false
        }
    }

    func stop() { work?.cancel() }
}

struct StorageCleanupView: View {
    @ObservedObject var session: StorageCleanupSession
    let language: AppLanguage
    let chooseFolder: () -> Void

    var selectAllLabel: String {
        let count = session.preview?.items.count ?? 0
        return language("全选（\(count) 项）", "Select all (\(count))")
    }

    var selectionLabel: String {
        let bytes = session.preview?.items.filter { session.selected.contains($0.id) }.reduce(Int64(0)) { $0 + $1.bytes } ?? 0
        return language("已选 \(session.selected.count) 项 · ", "Selected \(session.selected.count) · ") + size(bytes)
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatStyle(style: .file).locale(Locale(identifier: language.rawValue)).format(bytes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(language("清理范围", "Cleanup scope"), selection: Binding(get: { session.category }, set: session.choose)) {
                ForEach(StorageCleanupCategory.allCases, id: \.self) { kind in Text(kind.title(language)).tag(kind) }
            }.pickerStyle(.segmented).disabled(session.busy)
            Text(session.category.detail(language)).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("~/" + session.category.relativeDirectory).font(.callout.monospaced())
                    .foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
                Button(language("选择文件夹并扫描…", "Choose Folder & Scan…"), action: chooseFolder)
                    .disabled(session.busy)
                    .accessibilityIdentifier("DualDock.Storage.ChooseFolder")
            }
            Divider()
            if let items = session.preview?.items, !items.isEmpty {
                Toggle(selectAllLabel,
                       isOn: Binding(get: { session.selected.count == items.count }, set: { all in
                           session.selected = all ? Set(items.map(\.id)) : []
                       })).toggleStyle(.checkbox).disabled(session.busy)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(items) { item in
                            Toggle(isOn: Binding(get: { session.selected.contains(item.id) }, set: { on in
                                if on { session.selected.insert(item.id) } else { session.selected.remove(item.id) }
                            })) {
                                HStack {
                                    Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                                    Spacer()
                                    Text(size(item.bytes)).monospacedDigit().foregroundStyle(.secondary)
                                }
                            }.toggleStyle(.checkbox).disabled(session.busy)
                        }
                    }
                }
            } else {
                Spacer(minLength: 1)
                HStack {
                    Spacer()
                    if session.busy { ProgressView().controlSize(.small) }
                    Text(session.message ?? (session.busy ? language("处理中…", "Working…") :
                        language("扫描后可勾选要移入废纸篓的文件。", "Scan to review the files and choose which to move to Trash.")))
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    Spacer()
                }
                Spacer(minLength: 1)
            }
            Divider()
            HStack {
                Text(selectionLabel)
                    .monospacedDigit()
                Spacer()
                Button(language("移入废纸篓", "Move to Trash")) { session.move(language) }
                    .disabled(session.busy || session.selected.isEmpty)
                    .accessibilityIdentifier("DualDock.Storage.Trash")
            }
            Text(language("可在访达的废纸篓中放回文件。清倒废纸篓后才会释放磁盘空间。", "Restore files from the Finder Trash. Disk space is reclaimed when you empty the Trash."))
                .font(.caption).foregroundStyle(.secondary)
        }.padding(20)
    }
}
