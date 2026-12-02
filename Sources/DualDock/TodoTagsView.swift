import AppKit
import SwiftUI

struct TodoTagsView: View {
    @ObservedObject var store: TodoStore
    let itemID: UUID?
    let back: () -> Void
    @Environment(\.dualDockLanguage) private var language
    @State private var name = ""
    @State private var renaming: UUID?
    @State private var invalidName = false
    @FocusState private var typing: Bool

    private var available: [TodoTag] {
        if renaming != nil || name.isEmpty { return store.tags }
        return store.tags.filter { $0.name.localizedCaseInsensitiveContains(name) }
    }

    var body: some View {
        HStack {
            Button(action: back) {
                Label("ToDo", systemImage: "chevron.backward")
            }.buttonStyle(.link).accessibilityIdentifier("DualDock.Todo.Tags.Back")
            Spacer()
            Text(itemID == nil ? language("管理标签", "Manage tags") : language("待办标签", "Task tags"))
                .font(ToolCardStyle.title)
        }
        if let itemID, let item = store.item(itemID) {
            Text(item.title).font(.subheadline).lineLimit(2)
        }
        if !available.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(available) { tag in
                        HStack {
                            if let itemID {
                                Button { _ = store.toggleTag(tag.id, on: itemID) } label: {
                                    let selected = store.item(itemID)?.tagIDs.contains(tag.id) == true
                                    HStack(spacing: 8) {
                                        Image(systemName: selected ? "checkmark.square.fill" : "square")
                                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                                        Text(tag.name).lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(store.item(itemID)?.tagIDs.contains(tag.id) == true ? .isSelected : [])
                                .accessibilityIdentifier("DualDock.Todo.Tag.Assign." + tag.id.uuidString)
                            } else {
                                Image(systemName: "tag").foregroundStyle(.secondary)
                                Text(tag.name).lineLimit(1)
                                Spacer()
                            }
                            Menu {
                                Button(language("重命名…", "Rename…")) {
                                    renaming = tag.id
                                    name = tag.name
                                    invalidName = false
                                    typing = true
                                }
                                if itemID == nil {
                                    Button(language("删除标签", "Delete tag"), role: .destructive) {
                                        _ = store.deleteTag(tag.id)
                                        if renaming == tag.id { cancelRename() }
                                    }
                                }
                            } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .accessibilityLabel(language("标签操作", "Tag actions") + " · " + tag.name)
                            .accessibilityIdentifier("DualDock.Todo.Tag.Actions." + tag.id.uuidString)
                        }.frame(height: 29)
                    }
                }
            }.scrollBounceBehavior(.basedOnSize).frame(height: CGFloat(min(210, available.count * 29)))
        } else if store.tags.isEmpty {
            Text(language("还没有标签", "No tags yet")).font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 38)
        }
        Divider()
        HStack(spacing: 6) {
            TextField(renaming == nil ? language("查找或新建标签…", "Find or create a tag…") : language("标签名称", "Tag name"),
                      text: $name)
                .textFieldStyle(.roundedBorder).focused($typing)
                .onSubmit {
                    if (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true { submit() }
                }
                .accessibilityIdentifier("DualDock.Todo.Tag.Name")
            if renaming != nil {
                Button(language("取消", "Cancel"), action: cancelRename).controlSize(.small)
            }
            Button(renaming != nil ? language("保存", "Save") : language("添加", "Add"), action: submit)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("DualDock.Todo.Tag.Submit")
        }
        if invalidName {
            Text(language("请使用其他标签名称。", "Choose a different tag name."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func cancelRename() {
        renaming = nil
        invalidName = false
        name = ""
    }

    private func submit() {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if let renaming {
            guard store.renameTag(renaming, to: title) else { invalidName = true; return }
        } else {
            guard let id = store.createTag(title) else { return }
            if let itemID, store.item(itemID)?.tagIDs.contains(id) == false {
                guard store.toggleTag(id, on: itemID) else { return }
            }
        }
        cancelRename()
    }
}
