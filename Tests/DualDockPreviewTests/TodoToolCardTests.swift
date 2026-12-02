import AppKit
import SwiftUI
import XCTest
@testable import DualDock

@MainActor
final class TodoToolCardTests: XCTestCase {
    private func temporaryStore() throws -> TodoStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return TodoStore(directory: directory)
    }

    private func eventually(file: StaticString = #filePath, line: UInt = #line,
                            _ predicate: () -> Bool) async throws {
        for _ in 0..<100 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("Native ToDo panel did not reach the expected state", file: file, line: line)
    }

    private func click(_ panel: NSWindow, x: CGFloat, y: CGFloat) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        panel.sendEvent(try event(.leftMouseDown))
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) {
            panel.sendEvent(release)
        }
    }

    private func firstField(_ view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap(firstField).first
    }

    private func capture<V: View>(_ view: V, language: AppLanguage, name: String) async throws {
        let host = NSHostingController(rootView: view.environment(\.dualDockLanguage, language)
            .environment(\.locale, Locale(identifier: language.rawValue))
            .environment(\.colorScheme, language == .english ? .light : .dark)
            .background(Color(nsColor: .windowBackgroundColor)))
        let size = host.sizeThatFits(in: NSSize(width: 500, height: 600))
        XCTAssertEqual(size.width, 362, accuracy: 1)
        XCTAssertLessThan(size.height, 480)
        let rect = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: language == .english ? .aqua : .darkAqua)
        window.contentView = host.view
        host.view.frame = rect
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(60))
        host.view.layoutSubtreeIfNeeded()
        if let folder = ProcessInfo.processInfo.environment["DUALDOCK_TODO_RENDER_DIR"] {
            let url = URL(fileURLWithPath: folder)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: rect))
            host.view.cacheDisplay(in: rect, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: url.appendingPathComponent(name + ".png"))
        }
    }

    func testRenderTodayWithNestedTasksAndTagsInBothLanguages() async throws {
        let store = try temporaryStore()
        let day = TodoStore.dayKey(for: .now)
        let work = try XCTUnwrap(store.createTag("工作"))
        let version = try XCTUnwrap(store.createTag("3.1"))
        let parent = try XCTUnwrap(store.add("准备版本评审", day: day, tagIDs: [work, version]))
        let child = try XCTUnwrap(store.addChild("核对工具页", to: parent, tagIDs: [version]))
        _ = store.addChild("检查完成记录", to: child)
        _ = store.add("整理本周笔记", day: day)
        try await capture(TodoToolDetail(store: store), language: .simplifiedChinese, name: "todo-today-zh")
        try await capture(TodoToolDetail(store: store), language: .english, name: "todo-today-en")
    }

    func testRealCardTextInputAndParentCompletionRevealHistory() async throws {
        _ = NSApplication.shared
        let store = try temporaryStore()
        let day = TodoStore.dayKey(for: .now)
        let parent = try XCTUnwrap(store.add("Parent", day: day))
        let child = try XCTUnwrap(store.addChild("Child", to: parent))
        let grandchild = try XCTUnwrap(store.addChild("Leaf", to: child))
        let left = NSScreen.screens.map(\.frame.minX).min() ?? 0
        let panel = NSPanel(contentRect: CGRect(x: left - 3000, y: 80, width: 120, height: 44),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: TodoToolCardView(store: store, onDetailChange: { _ in })
            .environment(\.dualDockLanguage, .simplifiedChinese))
        panel.orderBack(nil)
        defer { panel.close() }
        try await Task.sleep(for: .milliseconds(80))
        try click(panel, x: 60, y: 22)
        func detail() -> DockToolDetailPanel? { panel.childWindows?.compactMap { $0 as? DockToolDetailPanel }.first }
        try await eventually { detail()?.isVisible == true }
        let opened = try XCTUnwrap(detail())
        let input = try XCTUnwrap(firstField(try XCTUnwrap(opened.contentView)))
        let center = input.convert(NSPoint(x: input.bounds.midX, y: input.bounds.midY), to: nil)
        try click(opened, x: center.x, y: center.y)
        let editor = try XCTUnwrap(opened.firstResponder as? NSTextView)
        let initialHeight = opened.frame.height
        editor.setMarkedText("待办", selectedRange: NSRange(location: 2, length: 0), replacementRange: editor.selectedRange())
        XCTAssertFalse(store.rows(on: day, includeCompleted: true).contains { $0.item.title == "待办" })
        editor.insertText("待办", replacementRange: editor.markedRange())
        // This goes through the native field editor and the SwiftUI onSubmit action.
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await eventually { store.rows(on: day, includeCompleted: false).contains { $0.item.title == "待办" } }
        try await eventually { opened.frame.height >= initialHeight + 34 }
        // The presenter grows upward after the fourth row is inserted.
        // Locate the first checkbox from the live header, not the old field.
        try click(opened, x: 26, y: opened.frame.height - 87)
        try await eventually { store.item(grandchild)?.completedAt != nil }
        XCTAssertNotNil(store.item(parent)?.completedAt)
        XCTAssertEqual(store.rows(on: day, includeCompleted: false).map(\.item.title), ["待办"])
        try await Task.sleep(for: .milliseconds(650))
        try await eventually { opened.frame.height < 208 }
        let shortHeight = opened.frame.height
        try click(opened, x: opened.frame.width - 48, y: shortHeight - 24)
        try await eventually { opened.frame.height >= shortHeight + 70 }
        XCTAssertEqual(store.completed(on: day).count, 3)
        opened.cancelOperation(nil)
    }
}

extension TodoToolCardTests {
    @MainActor
    private final class MenuChoice: NSObject {
        let title: String
        weak var menu: NSMenu?
        var picked = false

        init(_ title: String) { self.title = title }

        @objc func choose() {
            guard let menu else { return }
            if let index = menu.items.firstIndex(where: { $0.title == title && $0.isEnabled }) {
                picked = true
                menu.performActionForItem(at: index)
            }
            menu.cancelTrackingWithoutAnimation()
        }
    }

    private func openMenu(_ panel: NSWindow, x: CGFloat, top: CGFloat, choosing title: String,
                          file: StaticString = #filePath, line: UInt = #line) throws {
        let choice = MenuChoice(title)
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                             object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                choice.menu = menu
                let timer = Timer(timeInterval: 0.06, target: choice, selector: #selector(MenuChoice.choose),
                                  userInfo: nil, repeats: false)
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try click(panel, x: x, y: panel.frame.height - top)
        XCTAssertTrue(choice.picked, "Missing enabled action: " + title, file: file, line: line)
    }

    func testNativeMenusIndentTagAndFilterWithinOnePanel() async throws {
        _ = NSApplication.shared
        let store = try temporaryStore()
        let day = TodoStore.dayKey(for: .now)
        let root = try XCTUnwrap(store.add("发布", day: day))
        let child = try XCTUnwrap(store.addChild("检查", to: root))
        let task = try XCTUnwrap(store.add("核对", day: day))
        _ = store.add("其他", day: day)
        let left = NSScreen.screens.map(\.frame.minX).min() ?? 0
        let panel = NSPanel(contentRect: CGRect(x: left - 3000, y: 80, width: 120, height: 44),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: TodoToolCardView(store: store, onDetailChange: { _ in })
            .environment(\.dualDockLanguage, .simplifiedChinese))
        panel.orderBack(nil)
        defer { panel.close() }
        try await Task.sleep(for: .milliseconds(80))
        try click(panel, x: 60, y: 22)
        func detail() -> DockToolDetailPanel? { panel.childWindows?.compactMap { $0 as? DockToolDetailPanel }.first }
        try await eventually { detail()?.isVisible == true }
        let opened = try XCTUnwrap(detail())
        let fullHeight = opened.frame.height
        try openMenu(opened, x: 334, top: 157, choosing: "增加缩进")
        try await eventually { store.item(task)?.parentID == root }
        try openMenu(opened, x: 334, top: 157, choosing: "增加缩进")
        try await eventually { store.item(task)?.parentID == child }

        try openMenu(opened, x: 320, top: 53, choosing: "管理标签…")
        func field() -> NSTextField? { opened.contentView.flatMap(firstField) }
        try await eventually { field()?.placeholderString == "查找或新建标签…" }
        let input = try XCTUnwrap(field())
        let center = input.convert(NSPoint(x: input.bounds.midX, y: input.bounds.midY), to: nil)
        try click(opened, x: center.x, y: center.y)
        let editor = try XCTUnwrap(opened.firstResponder as? NSTextView)
        editor.setMarkedText("测试标签", selectedRange: NSRange(location: 4, length: 0), replacementRange: editor.selectedRange())
        XCTAssertTrue(store.tags.isEmpty)
        editor.insertText("测试标签", replacementRange: editor.markedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await eventually { store.tags.first?.name == "测试标签" }
        let tag = try XCTUnwrap(store.tags.first)
        try await Task.sleep(for: .milliseconds(130))
        try click(opened, x: 39, y: opened.frame.height - 24)
        try await Task.sleep(for: .milliseconds(130))
        try await eventually { field()?.placeholderString == "添加待办…" && opened.frame.height == fullHeight }
        try openMenu(opened, x: 334, top: 157, choosing: "标签…")
        try await eventually { field()?.placeholderString == "查找或新建标签…" }
        try await Task.sleep(for: .milliseconds(120))
        try click(opened, x: 46, y: opened.frame.height - 78)
        try await eventually { store.item(task)?.tagIDs.contains(tag.id) == true }
        try click(opened, x: 39, y: opened.frame.height - 24)
        try await Task.sleep(for: .milliseconds(130))
        try await eventually { field()?.placeholderString == "添加待办…" && opened.frame.height == fullHeight }
        try openMenu(opened, x: 320, top: 53, choosing: "测试标签")
        try await eventually { opened.frame.height == fullHeight - 35 }
        XCTAssertEqual(store.rows(on: day, includeCompleted: false, tagIDs: [tag.id]).map(\.id), [root, child, task])
        try openMenu(opened, x: 320, top: 53, choosing: "所有标签")
        try await eventually { opened.frame.height == fullHeight }
        opened.cancelOperation(nil)
    }
}
