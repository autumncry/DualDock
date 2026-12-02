import AppKit
import SwiftUI

struct TodoShelfFace: View {
    var body: some View {
        ViewThatFits(in: .horizontal) {
            Label("ToDo", systemImage: "checklist")
                .labelStyle(TodoFaceLabelStyle())
                .fixedSize()
            Text(verbatim: "ToDo").font(ToolCardStyle.compactValue)
        }
        .accessibilityLabel("ToDo")
    }
}

private struct TodoFaceLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.foregroundStyle(.teal)
            configuration.title.font(ToolCardStyle.faceValue)
        }
    }
}

struct TodoToolCardView: View {
    let store: TodoStore
    var onDetailChange: (Bool) -> Void
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            TodoShelfFace().frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("ToDo")
        .accessibilityIdentifier("DualDock.Tool.todo")
        .toolCardPopover(isPresented: $open) { TodoToolDetail(store: store) }
        .onChange(of: open) { _, value in onDetailChange(value) }
        .onDisappear { onDetailChange(false) }
    }
}

struct TodoToolDetail: View {
    @ObservedObject var store: TodoStore
    @Environment(\.dualDockLanguage) private var language
    @State private var history = false
    @State private var today = TodoStore.dayKey(for: .now)
    @State private var filter: Set<UUID> = []
    @State private var flashing: Set<UUID> = []
    @State private var tagsPage: TagsPage?
    @State private var draft = ""
    @State private var draftDay: String?
    @State private var target = Target.newRoot
    @FocusState private var typing: Bool

    private enum TagsPage: Equatable { case all, item(UUID) }
    private enum Target: Equatable { case newRoot, sibling(UUID), child(UUID), rename(UUID) }
    private struct Section: Identifiable {
        let id: String
        let rows: [TodoRow]
    }

    private var sections: [Section] {
        let days = history ? store.days : [today]
        return days.compactMap { day in
            var rows = store.rows(on: day, includeCompleted: history, tagIDs: filter)
            if !history, !flashing.isEmpty {
                let present = Set(rows.map(\.id)).union(flashing)
                rows = store.rows(on: day, includeCompleted: true, tagIDs: filter).filter { present.contains($0.id) }
            }
            return rows.isEmpty ? nil : Section(id: day, rows: rows)
        }
    }

    var body: some View {
        ToolCardPanel(width: 362, spacing: 10) {
            if let tagsPage {
                let itemID: UUID? = if case .item(let id) = tagsPage { id } else { nil }
                TodoTagsView(store: store, itemID: itemID) { self.tagsPage = nil }
            } else {
                ToolCardHeading("ToDo", symbol: "checklist", tint: .teal) {
                    Picker(language("显示范围", "Show"), selection: $history) {
                        Text(language("今天", "Today")).tag(false)
                        Text(language("完整列表", "All tasks")).tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
                    .accessibilityIdentifier("DualDock.Todo.Scope")
                }
                HStack(spacing: 6) {
                    Text(history ? language("按记录日期", "By recorded date") : dayTitle(today))
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    filterMenu
                }
                taskList
                Divider()
                composer
            }
            if let issue = store.saveIssue {
                Text(language(issue.chinese, issue.english)).font(.caption).foregroundStyle(.red)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("DualDock.Todo.Detail")
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refreshDay() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in refreshDay() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in refreshDay() }
        .onChange(of: store.tags.map(\.id)) { _, ids in filter.formIntersection(Set(ids)) }
    }

    private var filterMenu: some View {
        Menu {
            if !store.tags.isEmpty {
                Button(language("所有标签", "All tags")) { filter.removeAll() }
                Divider()
                ForEach(store.tags) { tag in
                    Toggle(tag.name, isOn: Binding(
                        get: { filter.contains(tag.id) },
                        set: { on in if on { filter.insert(tag.id) } else { filter.remove(tag.id) } }
                    ))
                }
                Divider()
            }
            Button(language("管理标签…", "Manage tags…")) { tagsPage = .all }
        } label: {
            Label(filter.isEmpty ? language("标签", "Tags") : language("已选 \(filter.count)", "\(filter.count) selected"),
                  systemImage: "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton).fixedSize().controlSize(.small)
        .accessibilityIdentifier("DualDock.Todo.Filter")
    }

    @ViewBuilder private var taskList: some View {
        let groups = sections
        if groups.isEmpty {
            Text(!filter.isEmpty ? language("没有匹配标签的待办", "No tasks match these tags")
                 : history ? language("还没有待办", "No tasks yet") : language("今天没有待办", "No tasks for today"))
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 46)
        } else {
            let rowCount = groups.reduce(0) { $0 + $1.rows.count }
            let viewport = min(292, rowCount * 35 + (history ? groups.count * 23 : 0))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        if history {
                            Text(dayTitle(group.id)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .frame(height: 23)
                        }
                        ForEach(group.rows) { row in
                            TodoTaskRow(row: row, store: store, onToggle: { toggle(row) },
                                        edit: { begin(.rename(row.id), item: row.item) },
                                        addSibling: { begin(.sibling(row.id), item: row.item) },
                                        addChild: { begin(.child(row.id), item: row.item) },
                                        editTags: { tagsPage = .item(row.id) })
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize).frame(height: CGFloat(viewport))
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let caption = targetCaption {
                HStack {
                    Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button { resetDraft() } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.plain).accessibilityLabel(language("取消编辑", "Cancel editing"))
                }
            }
            HStack(spacing: 7) {
                TextField(targetPlaceholder, text: Binding(get: { draft }, set: { value in
                    if draft.isEmpty && !value.isEmpty && target == .newRoot { draftDay = today }
                    draft = value
                }))
                .textFieldStyle(.roundedBorder).focused($typing)
                .onSubmit { if !hasMarkedText { submit() } }
                .accessibilityIdentifier("DualDock.Todo.Input")
                Button { submit() } label: {
                    Image(systemName: isRenaming ? "checkmark" : "plus").frame(minWidth: 14)
                }
                .buttonStyle(.borderedProminent).disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help(targetPlaceholder).accessibilityLabel(isRenaming ? language("保存", "Save") : language("添加待办", "Add task"))
                .accessibilityIdentifier("DualDock.Todo.Submit")
            }
        }
    }

    private var isRenaming: Bool { if case .rename = target { return true }; return false }
    private var targetPlaceholder: String { isRenaming ? language("待办名称", "Task name") : language("添加待办…", "Add a task…") }

    private var targetCaption: String? {
        switch target {
        case .newRoot: return draft.isEmpty || draftDay == today ? nil : draftDay.map(dayTitle)
        case .rename: return language("编辑待办", "Edit task")
        case .sibling(let id):
            return store.item(id).map { language("与「\($0.title)」同级", "Same level as “\($0.title)”") }
        case .child(let id):
            return store.item(id).map { language("「\($0.title)」的子项", "Subtask of “\($0.title)”") }
        }
    }

    private var hasMarkedText: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    private func begin(_ newTarget: Target, item: TodoItem) {
        target = newTarget
        draftDay = item.day
        draft = isRenaming ? item.title : ""
        typing = true
    }

    private func submit() {
        let title = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let day = draftDay ?? today
        let next: UUID?
        switch target {
        case .newRoot: next = store.add(title, day: day, tagIDs: filter)
        case .sibling(let id): next = store.add(title, day: day, after: id, tagIDs: filter)
        case .child(let id): next = store.addChild(title, to: id, tagIDs: filter)
        case .rename(let id):
            guard store.rename(id, to: title) else { return }
            resetDraft()
            return
        }
        guard let next else { return }
        // Keep the field ready for another sibling; root-level entries default
        // to today again so an open panel rolls over correctly at midnight.
        let wasNested = store.item(next)?.parentID != nil
        if wasNested { target = .sibling(next); draftDay = day } else { target = .newRoot; draftDay = nil }
        draft = ""
        typing = true
    }

    private func resetDraft() { target = .newRoot; draft = ""; draftDay = nil }

    private func toggle(_ row: TodoRow) {
        if row.item.completedAt != nil { _ = store.restore(row.id); return }
        let previous = history ? [] : store.rows(on: today, includeCompleted: false, tagIDs: filter).map(\.id)
        guard store.complete(row.id), !history else { return }
        let completed = Set(previous.filter { store.item($0)?.completedAt != nil })
        flashing.formUnion(completed)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(550))
            flashing.subtract(completed)
        }
    }

    private func refreshDay() {
        let next = TodoStore.dayKey(for: .now)
        if today != next && draft.isEmpty { resetDraft() }
        today = next
    }

    private func dayTitle(_ key: String) -> String {
        guard let date = TodoStore.date(for: key) else { return key }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        return date.formatted(Date.FormatStyle(locale: Locale(identifier: language.rawValue), calendar: calendar,
                                               timeZone: calendar.timeZone).year().month().day().weekday())
    }
}

private struct TodoTaskRow: View {
    let row: TodoRow
    @ObservedObject var store: TodoStore
    let onToggle: () -> Void
    let edit: () -> Void
    let addSibling: () -> Void
    let addChild: () -> Void
    let editTags: () -> Void
    @Environment(\.dualDockLanguage) private var language
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var hover = false
    @FocusState private var focused: Focus?
    private enum Focus: Hashable { case check, title, menu }

    var body: some View {
        let done = row.item.completedAt != nil
        let labels = store.tags.filter { row.item.tagIDs.contains($0.id) }.map(\.name)
        HStack(spacing: 5) {
            Button(action: onToggle) {
                ZStack {
                    Circle().fill(.secondary.opacity(0.55)).frame(width: 4, height: 4)
                        .opacity(hover || focused != nil || voiceOver || done ? 0 : 1)
                    Image(systemName: done ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15)).foregroundStyle(done ? Color.teal : .secondary)
                        .opacity(hover || focused != nil || voiceOver || done ? 1 : 0)
                }
                .frame(width: 20, height: 27).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focused($focused, equals: .check)
            .accessibilityLabel(done ? language("恢复待办", "Restore task") : language("完成待办", "Complete task"))
            .accessibilityValue(row.item.title)
            .accessibilityIdentifier("DualDock.Todo.Toggle." + row.id.uuidString)
            Button(action: edit) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.item.title).lineLimit(1).strikethrough(done)
                        .foregroundStyle(done || row.isContext ? Color.secondary : .primary)
                    if !labels.isEmpty {
                        Text(labels.map { "#" + $0 }.joined(separator: "  ")).font(.caption2)
                            .lineLimit(1).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focused($focused, equals: .title)
            .help(row.item.title)
            Menu {
                Button(language("编辑名称…", "Edit name…"), action: edit)
                Button(language("标签…", "Tags…"), action: editTags)
                Divider()
                Button(language("添加同级待办", "Add sibling"), action: addSibling)
                    .disabled(done)
                Button(language("添加子待办", "Add subtask"), action: addChild)
                    .disabled(done || row.depth >= 2)
                Divider()
                Button(language("增加缩进", "Indent")) { _ = store.indent(row.id) }
                    .disabled(!store.canIndent(row.id))
                Button(language("减少缩进", "Outdent")) { _ = store.outdent(row.id) }
                    .disabled(!store.canOutdent(row.id))
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().focused($focused, equals: .menu)
            .accessibilityLabel(language("待办操作", "Task actions") + " · " + row.item.title)
            .accessibilityIdentifier("DualDock.Todo.Actions." + row.id.uuidString)
        }
        .padding(.leading, CGFloat(row.depth) * 15).frame(height: 35)
        .contentShape(Rectangle()).onHover { hover = $0 }
        .onKeyPress(characters: CharacterSet(charactersIn: "[]")) { key in
            guard key.modifiers == .command, focused != nil else { return .ignored }
            if key.characters == "]" { _ = store.indent(row.id) } else { _ = store.outdent(row.id) }
            return .handled
        }
    }
}
