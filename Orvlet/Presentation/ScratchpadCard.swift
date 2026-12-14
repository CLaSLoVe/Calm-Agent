import SwiftUI

enum Scratchpad: Codable, Equatable {
    struct Item: Identifiable, Codable, Equatable {
        var id = UUID()
        var text: String
        var done = false
    }

    case note(String)
    case checklist([Item])

    var card: EverydayCard {
        switch self {
        case .note: .note
        case .checklist: .checklist
        }
    }

    func status(chinese: Bool) -> String {
        switch self {
        case .note(let text): return String(text.count) + (chinese ? " 字" : " chars")
        case .checklist(let items): return "\(items.filter(\.done).count) / \(items.count)"
        }
    }
}

extension AppModel {
    func updateScratchpad(_ id: UUID, _ pad: Scratchpad) {
        guard let index = sideTasks.firstIndex(where: { $0.id == id }),
              sideTasks[index].scratchpad?.card == pad.card, sideTasks[index].scratchpad != pad else { return }
        var task = sideTasks[index]
        task.scratchpad = pad
        task.status = pad.status(chinese: CommandBarLanguage(interfaceLanguage: settings.preferredInterfaceLanguage).usesChinese())
        sideTasks[index] = task
    }
}

struct ScratchpadCard: View {
    @ObservedObject var model: AppModel
    let id: UUID
    @State private var draft = ""
    @FocusState private var adding: Bool
    private var pad: Scratchpad? { model.sideTasks.first { $0.id == id }?.scratchpad }
    private var language: CommandBarLanguage { CommandBarLanguage(interfaceLanguage: model.settings.preferredInterfaceLanguage) }

    var body: some View {
        VStack(spacing: 10) {
            switch pad {
            case .note(let text):
                TextEditor(text: Binding(get: {
                    if case .note(let latest) = pad { return latest }
                    return text
                }, set: { model.updateScratchpad(id, .note($0)) }))
                    .font(.system(size: 15)).lineSpacing(5).scrollContentBackground(.hidden)
                    .accessibilityLabel(language.text("便签", "Note")).accessibilityIdentifier("note-editor")
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text(language.text("写点什么…", "Write a note…")).foregroundStyle(.tertiary)
                                .font(.system(size: 15)).padding(.leading, 5).allowsHitTesting(false)
                        }
                    }
                HStack {
                    Text(pad?.status(chinese: language.usesChinese()) ?? "").font(.system(size: 11))
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    } label: { Image(systemName: "doc.on.doc").frame(width: 26, height: 24) }
                    .buttonStyle(.plain).disabled(text.isEmpty).help(language.text("复制全文", "Copy note"))
                }.foregroundStyle(.secondary)
            case .checklist(let items):
                list(items)
            case nil: EmptyView()
            }
        }
        .frame(maxWidth: 680).padding(.horizontal, 18).padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: pad) {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            model.persistTaskShelf()
        }
        .onDisappear { model.persistTaskShelf() }
    }

    private func list(_ items: [Scratchpad.Item]) -> some View {
        VStack(spacing: 8) {
            if !items.isEmpty {
                HStack(spacing: 10) {
                    ProgressView(value: Double(items.filter(\.done).count), total: Double(items.count))
                        .tint(model.accent).controlSize(.small)
                    Text(pad?.status(chinese: false) ?? "").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(items) { item in
                        row(item)
                            .draggable(id.uuidString + ":" + item.id.uuidString)
                            .dropDestination(for: String.self) { values, _ in
                                guard let value = values.first, let from = items.firstIndex(where: { id.uuidString + ":" + $0.id.uuidString == value }),
                                      let to = items.firstIndex(where: { $0.id == item.id }), from != to else { return false }
                                var reordered = items
                                reordered.insert(reordered.remove(at: from), at: to)
                                model.updateScratchpad(id, .checklist(reordered))
                                return true
                            }
                    }
                }
            }
            HStack(spacing: 8) {
                Button(action: add) { Image(systemName: "plus").frame(width: 22, height: 26) }
                    .buttonStyle(.plain).disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel(language.text("添加", "Add")).accessibilityIdentifier("list-add")
                TextField(language.text("添加待办", "Add a task"), text: $draft).textFieldStyle(.plain)
                    .focused($adding).onSubmit(add).accessibilityIdentifier("list-input")
            }.padding(.horizontal, 8).padding(.vertical, 4).background(model.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func add() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, case .checklist(let items) = pad else { return }
        model.updateScratchpad(id, .checklist(items + [.init(text: text)]))
        draft = ""
        adding = true
    }

    private func edit(_ item: Scratchpad.Item, _ change: (inout Scratchpad.Item) -> Void) {
        guard case .checklist(var items) = pad, let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        change(&items[index])
        model.updateScratchpad(id, .checklist(items))
    }

    private func row(_ item: Scratchpad.Item) -> some View {
        HStack(spacing: 8) {
            Button { edit(item) { $0.done.toggle() } } label: {
                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16)).foregroundStyle(item.done ? model.accent : Color.secondary)
                    .frame(width: 24, height: 30)
            }.buttonStyle(.plain).accessibilityLabel(item.text).accessibilityIdentifier("list-toggle")
            TextField(language.text("待办", "Task"), text: Binding(get: { item.text }, set: { text in edit(item) { $0.text = text } }), axis: .vertical)
                .textFieldStyle(.plain).strikethrough(item.done).foregroundStyle(item.done ? .secondary : .primary)
            Button {
                guard case .checklist(let items) = pad else { return }
                model.updateScratchpad(id, .checklist(items.filter { $0.id != item.id }))
            } label: { Image(systemName: "xmark").font(.system(size: 10)).frame(width: 24, height: 30) }
            .buttonStyle(.plain).foregroundStyle(.tertiary).accessibilityLabel(language.text("删除", "Delete") + " " + item.text)
        }
        .padding(.vertical, 2).contentShape(Rectangle())
    }
}
