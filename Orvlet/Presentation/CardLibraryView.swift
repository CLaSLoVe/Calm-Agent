import AppKit
import Combine
import SwiftUI

private enum LibrarySection: String, CaseIterable {
    case all, builtIn, recent, open, favorites, trash

    var symbol: String {
        switch self {
        case .all: "square.grid.2x2"
        case .builtIn: "square.stack"
        case .recent: "clock"
        case .open: "rectangle.stack"
        case .favorites: "star"
        case .trash: "trash"
        }
    }

    func title(_ model: AppModel) -> String {
        switch self {
        case .builtIn: "Built-in"
        case .all: model.userText("全部卡片", "All Cards")
        case .recent: model.userText("最近使用", "Recent")
        case .open: model.userText("已打开", "Open")
        case .favorites: model.userText("收藏", "Favorites")
        case .trash: model.userText("回收站", "Trash")
        }
    }

    func includes(_ item: LibraryItem) -> Bool {
        if item.trashed { return self == .trash }
        switch self {
        case .builtIn: return item.builtIn
        case .all, .recent: return !item.builtIn || item.updated != .distantPast || item.isOpen
        case .open: return item.isOpen
        case .favorites: return item.favorite
        case .trash: return false
        }
    }
}

private enum LibraryFrame: Hashable {
    case card(UUID), trash
}

private struct LibraryFrames: PreferenceKey {
    static let defaultValue = [LibraryFrame: CGRect]()
    static func reduce(value: inout [LibraryFrame: CGRect], nextValue: () -> [LibraryFrame: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private extension View {
    func measureLibraryFrame(_ key: LibraryFrame) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: LibraryFrames.self, value: [key: proxy.frame(in: .named("library"))])
            }
        }
    }
}

struct CardLibraryView: View {
    static let minimumSize = NSSize(width: 628, height: 394)
    @ObservedObject var model: AppModel
    let commands: PassthroughSubject<String, Never>

    var body: some View {
        CardLibraryContent(model: model, items: model.libraryItems, commands: commands)
            .frame(minWidth: Self.minimumSize.width, minHeight: Self.minimumSize.height)
            .environment(\.calmReducedMotion, model.motionReduced)
            .preferredColorScheme(model.settings.appearance.scheme)
    }
}

private struct CardLibraryContent: View {
    let model: AppModel
    let items: [LibraryItem]
    let commands: PassthroughSubject<String, Never>
    @Environment(\.colorScheme) private var scheme
    @State private var section = LibrarySection.all
    @State private var grid = true
    @State private var byName = false
    // A quick action records usage immediately. Only a fresh visit or an
    // explicit sort should move existing tiles because of that timestamp.
    @State private var usageDates: [UUID: Date] = [:]
    @State private var openOrder: [UUID: Int] = [:]
    @State private var search = ""
    @FocusState private var searching: Bool
    @State private var selection = CardLibrarySelection()
    @State private var frames = [LibraryFrame: CGRect]()
    @State private var marquee: CGRect?
    @State private var beforeDrag: Set<UUID>?
    @State private var moving = Set<UUID>()
    @State private var overTrash = false
    @State private var insertion: (id: UUID, after: Bool)?
    @StateObject private var preview = CardLibraryDragPreview()
    @State private var undoStack = [[UUID: Date]]()
    @State private var purge = [UUID: Date]()
    @State private var emptyTrashRequest: [UUID: Date]?
    @State private var pendingDeletion:(ids:Set<UUID>,scope:String)?
    @State private var protectedNotice: UUID?
    @State private var toastID: UUID?
    @State private var countdown = 3

    private func refreshUsageOrder() {
        usageDates = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.updated) })
        openOrder = Dictionary(uniqueKeysWithValues: model.orderedTasks.enumerated().map { ($0.element.id, $0.offset) })
    }

    private var visible: [LibraryItem] {
        var matches = items.filter(section.includes)
        matches.sort {
            let lhs = usageDates[$0.id] ?? $0.updated
            let rhs = usageDates[$1.id] ?? $1.updated
            if lhs == .distantPast && rhs == .distantPast {
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            return lhs == rhs ? $0.id.uuidString < $1.id.uuidString : lhs > rhs
        }
        if section == .recent { matches = Array(matches.prefix(20)) }
        if section == .open && !byName {
            matches.sort { openOrder[$0.id, default: .max] < openOrder[$1.id, default: .max] }
        }
        if !search.isEmpty { matches.removeAll { !$0.title.localizedStandardContains(search) } }
        if byName { matches.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending } }
        return matches
    }

    var body: some View {
        let cards = visible
        let order = cards.map(\.id)
        let selected = cards.filter { selection.ids.contains($0.id) }
        HStack(spacing: 0) {
            sidebar
            Divider().opacity(0.55)
            VStack(spacing: 0) {
                if let entries = emptyTrashRequest {
                    emptyTrashConfirmation(entries)
                } else {
                    toolbar
                }
                if let error = model.lastActionError {
                    Text(verbatim: error).font(.callout).foregroundStyle(.red)
                        .padding(.horizontal, 16).padding(.bottom, 6)
                }
                if cards.isEmpty {
                    emptyState
                } else {
                    collection(cards, order: order, selected: selected)
                        .disabled(emptyTrashRequest != nil)
                        .allowsHitTesting(emptyTrashRequest == nil)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CalmVisualStyle.windowFill(scheme))
            .overlay(alignment: .bottom) {
                if emptyTrashRequest == nil {
                    if protectedNotice != nil {
                        Label(model.favoriteProtectionLabel, systemImage: "lock.fill")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule()).padding(.bottom, 15)
                            .accessibilityIdentifier("library-protected")
                    } else if toastID != nil, let last = undoStack.last { toast(count: last.count) }
                    else if selected.count > 1 { batch(selected) }
                }
            }
        }
        .coordinateSpace(name: "library")
        .onPreferenceChange(LibraryFrames.self) { frames = $0 }
        .overlay(alignment: .topLeading) {
            if let marquee {
                Rectangle().fill(Color.blue.opacity(0.09)).border(Color.blue.opacity(0.65), width: 1)
                    .frame(width: marquee.width, height: marquee.height)
                    .offset(x: marquee.minX, y: marquee.minY).allowsHitTesting(false)
            }
        }
        .onChange(of: order, initial: true) { _, ids in
            selection.ids.formIntersection(ids)
            for item in cards where usageDates[item.id] == nil { usageDates[item.id] = item.updated }
        }
        .onChange(of: byName) { _, _ in refreshUsageOrder() }
        .onChange(of: model.taskOrder) { _, _ in
            if section == .open { refreshUsageOrder() }
        }
        .onReceive(commands) { key in
            guard emptyTrashRequest == nil, pendingDeletion == nil, purge.isEmpty else { return }
            if key == "a" { selection = CardLibrarySelection(ids: Set(order), anchor: order.first) }
            if key == "z" { undo() }
            if key == "delete", !searching, section != .trash, !selected.isEmpty, moving.isEmpty, marquee == nil {
                trash(Set(selected.map(\.id)))
            }
        }
        .task(id: protectedNotice) {
            guard protectedNotice != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            protectedNotice = nil
        }
        .onReceive(model.$libraryDeletion.dropFirst()) { ids in
            guard model.cardLibraryWindow?.isVisible == true || model.isLiveTest || model.preferences !== UserDefaults.standard else { return }
            let receipt = stamps(for: Set(ids))
            guard !receipt.isEmpty else { return }
            undoStack.append(receipt)
            countdown = 3
            toastID = UUID()
        }
        .task(id: toastID) {
            guard toastID != nil else { return }
            while countdown > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                countdown -= 1
            }
            toastID = nil
        }
        .onDisappear { endDrag() }
        .alert(model.userText("删除所选卡片？", "Delete the selected cards?"), isPresented: Binding(get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }), presenting: pendingDeletion) { request in
            Button(model.userText("取消", "Cancel"), role: .cancel) {}
            Button(model.userText("删除", "Delete"), role: .destructive) { Task {
                guard model.trashReview(request.ids).scope == request.scope else { return }
                _ = await model.trashLibraryCards(request.ids)
            } }
        } message: { request in
            Text(model.trashWarning(request.ids))
        }
        .alert(model.userText("永久删除所选卡片？", "Permanently delete the selected cards?"),
               isPresented: Binding(get: { !purge.isEmpty }, set: { if !$0 { purge = [:] } }),
               presenting: purge) { entries in
            Button(model.userText("取消", "Cancel"), role: .cancel) {}
            Button(model.userText("永久删除", "Delete Permanently"), role: .destructive) {
                model.permanentlyDelete(entries)
            }
        } message: { _ in Text(model.userText("删除后无法恢复。", "You can’t undo this action.")) }
    }

    private var sidebar: some View {
        VStack(spacing: 4) {
            ForEach(LibrarySection.allCases, id: \.self) { tab in
                if tab == .trash {
                    Spacer()
                    tabButton(tab).measureLibraryFrame(.trash)
                } else { tabButton(tab) }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 16).frame(width: 158)
        .background(.regularMaterial)
    }

    private func tabButton(_ tab: LibrarySection) -> some View {
        let active = tab == section
        let target = tab == .trash && overTrash
        return Button {
            emptyTrashRequest = nil
            refreshUsageOrder()
            section = tab
            selection = CardLibrarySelection()
            search = ""
            searching = false
        } label: {
            HStack(spacing: 9) {
                Image(systemName: tab.symbol).frame(width: 18)
                    .foregroundStyle(target ? Color.red : CalmVisualStyle.tint(model.accent, scheme: scheme))
                Text(tab.title(model)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 10).frame(height: 33)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(target ? Color.red.opacity(0.11) : model.accent.opacity(active ? 0.16 : 0))
                    .animation(CalmMotion.response(reduced: model.motionReduced), value: active)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(CalmButtonStyle())
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("library-" + tab.rawValue)
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(section.title(model)).font(.system(size: 17, weight: .semibold, design: .rounded))
                .lineLimit(1).fixedSize()
            Spacer(minLength: 4)
            if section == .trash && items.contains(where: \.trashed) {
                Button(model.userText("清空回收站…", "Empty Trash…")) {
                    // Empty the whole Trash, independent of the current selection or search.
                    let entries = stamps(for: Set(items.filter(\.trashed).map(\.id)))
                    guard !entries.isEmpty else { return }
                    searching = false
                    emptyTrashRequest = entries
                }
                .controlSize(.small).fixedSize().accessibilityIdentifier("library-empty-trash")
            }
            if items.filter(section.includes).count > 8 || !search.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(model.userText("搜索", "Search"), text: $search)
                        .textFieldStyle(.plain).focused($searching).accessibilityIdentifier("library-search")
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help(model.userText("清除", "Clear"))
                    }
                }
                .font(.system(size: 12)).padding(.horizontal, 9).frame(minWidth: 104, maxWidth: 180).frame(height: 28)
                .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }
            Menu {
                Picker(model.userText("排序", "Sort"), selection: $byName) {
                    Text(section == .open ? model.userText("胶囊顺序", "Capsule Order")
                         : model.userText("最近使用", "Last Used")).tag(false)
                    Text(model.userText("名称", "Name")).tag(true)
                }.pickerStyle(.inline)
            } label: {
                Image(systemName: "arrow.up.arrow.down").frame(width: 25, height: 26)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(model.userText("排序", "Sort")).accessibilityIdentifier("library-sort")
            HStack(spacing: 0) {
                modeButton(true, icon: "square.grid.2x2", name: model.userText("网格", "Grid"))
                modeButton(false, icon: "list.bullet", name: model.userText("列表", "List"))
            }
            .padding(2).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(.horizontal, 22).frame(height: 61)
    }

    private func emptyTrashConfirmation(_ entries: [UUID: Date]) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.userText("清空回收站中的全部 \(entries.count) 项？", "Empty Trash (\(entries.count))?"))
                    .font(.system(size: 13, weight: .semibold))
                Text(model.userText("卡片、对话和专属附件将永久删除，无法恢复。",
                                    "Cards, chats and their attachments will be permanently deleted."))
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(model.userText("取消", "Cancel")) { emptyTrashRequest = nil }
                .keyboardShortcut(.cancelAction).accessibilityIdentifier("library-cancel-empty-trash")
            Button(model.userText("清空回收站", "Empty Trash"), role: .destructive) {
                emptyTrashRequest = nil
                model.permanentlyDelete(entries)
                guard model.lastActionError == nil else { return }
                search = ""
                selection = CardLibrarySelection()
                if let last = undoStack.last, last.keys.allSatisfy({ entries[$0] == last[$0] }) { toastID = nil }
            }
            .accessibilityIdentifier("library-confirm-empty-trash")
        }
        .controlSize(.small).padding(.horizontal, 22).padding(.vertical, 10).frame(minHeight: 61)
    }

    private func modeButton(_ useGrid: Bool, icon: String, name: String) -> some View {
        Button { grid = useGrid } label: {
            Image(systemName: icon).font(.system(size: 12, weight: .medium)).frame(width: 29, height: 24)
                .background(.background.opacity(grid == useGrid ? 1 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(CalmButtonStyle()).help(name).accessibilityLabel(name)
        .accessibilityIdentifier(useGrid ? "library-grid" : "library-list")
        .accessibilityAddTraits(grid == useGrid ? .isSelected : [])
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: search.isEmpty ? section.symbol : "magnifyingglass")
                .font(.system(size: 28, weight: .light))
            Text(!search.isEmpty ? model.userText("没有匹配的卡片", "No matching cards")
                 : section == .trash ? model.userText("回收站为空", "Trash is empty")
                 : model.userText("暂无卡片", "No cards here"))
                .font(.system(size: 13))
        }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func collection(_ cards: [LibraryItem], order: [UUID], selected: [LibraryItem]) -> some View {
        let columns = grid ? [GridItem(.adaptive(minimum: 256), spacing: 18)] : [GridItem(.flexible())]
        return GeometryReader { viewport in
            ScrollView {
                LazyVGrid(columns: columns, spacing: grid ? 17 : 4) {
                    ForEach(cards) { item in
                        let chosen = selection.ids.contains(item.id)
                        CardLibraryTile(model: model, item: item, grid: grid, selected: chosen, catalog: section == .builtIn) {
                            searching = false
                            selection = CardLibrarySelection(ids: [item.id], anchor: item.id)
                            if item.trashed { model.restoreLibraryCards([item.id]) }
                            else { model.openLibraryCard(item.id) }
                        } select: {
                            searching = false
                            selection.click(item.id, ordered: order, modifiers: NSEvent.modifierFlags)
                        } remove: {
                            trash([item.id])
                        }
                        .overlay {
                            if let insertion, insertion.id == item.id {
                                GeometryReader { geometry in
                                    if grid {
                                        Capsule().fill(Color.blue).frame(width: 2)
                                            .offset(x: insertion.after ? geometry.size.width + 8 : -10)
                                    } else {
                                        Capsule().fill(Color.blue).frame(height: 2)
                                            .offset(y: insertion.after ? geometry.size.height + 1 : -3)
                                    }
                                }.allowsHitTesting(false)
                            }
                        }
                        .measureLibraryFrame(.card(item.id))
                        .contextMenu { menu(chosen ? selected : [item]) }
                    }
                }
                .padding(.horizontal, 22).padding(.top, 4)
                // A transient overlay must not change the scroll range under the pointer.
                .padding(.bottom, 72)
                .frame(minHeight: viewport.size.height, alignment: .top)
                .background {
                    Color.clear.contentShape(Rectangle()).onTapGesture {
                        searching = false
                        selection = CardLibrarySelection()
                    }
                }
            }
            .simultaneousGesture(drag(cards))
            .id(section)
        }
    }

    private func drag(_ cards: [LibraryItem]) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("library"))
            .onChanged { value in
                if beforeDrag == nil {
                    searching = false
                    beforeDrag = NSEvent.modifierFlags.contains(.command) ? selection.ids : []
                    if let source = cards.first(where: { frames[.card($0.id)]?.contains(value.startLocation) == true }) {
                        if !selection.ids.contains(source.id) {
                            selection = CardLibrarySelection(ids: [source.id], anchor: source.id)
                        }
                        moving = selection.ids
                    }
                }
                if moving.isEmpty {
                    let box = CGRect(x: min(value.location.x, value.startLocation.x),
                                     y: min(value.location.y, value.startLocation.y),
                                     width: abs(value.translation.width), height: abs(value.translation.height))
                    marquee = box
                    let covered = cards.lazy.filter { frames[.card($0.id)]?.intersects(box) == true }.map(\.id)
                    selection = CardLibrarySelection(ids: (beforeDrag ?? []).union(covered))
                } else if section != .trash {
                    overTrash = frames[.trash]?.contains(value.location) == true
                    insertion = reorderTarget(at: value.location)
                    guard !model.isLiveTest, model.preferences === UserDefaults.standard,
                          let first = cards.first(where: { moving.contains($0.id) }) else { return }
                    let title = moving.count > 1 ? model.userText("\(moving.count) 张卡片", "\(moving.count) cards") : first.title
                    preview.move(to: NSEvent.mouseLocation, title: title, symbol: first.symbol)
                }
            }
            .onEnded { value in
                defer { endDrag() }
                guard !moving.isEmpty, section != .trash else { return }
                if frames[.trash]?.contains(value.location) == true {
                    trash(moving)
                } else if let target = reorderTarget(at: value.location), let source = moving.first {
                    let order = model.orderedTasks.map(\.id)
                    let next = order.drop(while: { $0 != target.id }).dropFirst().first
                    model.moveTask(source, before: target.after ? next : target.id)
                } else {
                    let point = NSEvent.mouseLocation
                    if model.capsuleFrame.contains(point) || model.cardLibraryWindow?.frame.contains(point) == false {
                        preview.dismiss()
                        model.libraryDrop(moving, at: point)
                    }
                }
            }
    }

    private func reorderTarget(at point: CGPoint) -> (id: UUID, after: Bool)? {
        guard section == .open, !byName, search.isEmpty, moving.count == 1,
              model.orderedTasks.contains(where: { moving.contains($0.id) }) else { return nil }
        for task in model.orderedTasks where !moving.contains(task.id) {
            guard let frame = frames[.card(task.id)], frame.insetBy(dx: -3, dy: -2).contains(point) else { continue }
            return (task.id, grid ? point.x > frame.midX : point.y > frame.midY)
        }
        return nil
    }

    private func endDrag() {
        insertion = nil
        preview.dismiss()
        moving.removeAll()
        beforeDrag = nil
        marquee = nil
        overTrash = false
    }

    @ViewBuilder private func menu(_ targets: [LibraryItem]) -> some View {
        let ids = Set(targets.map(\.id))
        if section == .trash {
            Button(model.userText("恢复", "Restore")) { model.restoreLibraryCards(ids) }
            Button(model.userText("永久删除…", "Delete Permanently…"), role: .destructive) {
                purge = stamps(for: ids)
            }
        } else {
            Button(model.userText("打开", "Open")) { open(targets) }
            if targets.count == 1, let item = targets.first {
                Button(model.userText("打开对话", "Open Chat")) { model.openTaskConversation(item.id) }
                if model.libraryHasOriginal(item.id) {
                    Button(model.userText("打开原件", "Open Original")) { model.openTaskFromDoubleClick(item.id) }
                }
                Button(model.userText("重命名…", "Rename…")) { model.promptLibraryRename(item.id) }
            }
            if targets.count > 1 { favoriteButton(targets) }
            Divider()
            if targets.contains(where: \.isOpen) {
                Button(model.userText("关闭", "Close")) { close(targets) }
            }
            if targets.contains(where: \.favorite) {
                Label(model.favoriteProtectionLabel, systemImage: "lock.fill")
            } else {
                Button(targets.contains(where: \.builtIn) ? model.userText("删除…", "Delete…") : model.deleteTaskLabel,
                       role: .destructive) { trash(ids) }
            }
        }
    }

    private func favoriteButton(_ targets: [LibraryItem]) -> some View {
        let undo = targets.allSatisfy(\.favorite)
        return Button(model.favoriteActionLabel(removing: undo)) {
            model.favoriteLibraryCards(Set(targets.map(\.id)), !undo)
        }
    }

    private func batch(_ targets: [LibraryItem]) -> some View {
        let ids = Set(targets.map(\.id))
        return HStack(spacing: 16) {
            Text(model.userText("已选 \(ids.count) 项", "\(ids.count) selected")).foregroundStyle(.secondary)
            if section == .trash {
                Button(model.userText("恢复", "Restore")) { model.restoreLibraryCards(ids) }
            } else {
                favoriteButton(targets)
                Button(model.userText("打开", "Open")) { open(targets) }
                if targets.contains(where: \.isOpen) {
                    Button(model.userText("关闭", "Close")) { close(targets) }
                }
                let protected = targets.contains(where: \.favorite)
                let label = protected ? model.favoriteProtectionHint : model.userText("删除", "Delete")
                Button { trash(ids) } label: {
                    Image(systemName: protected ? "lock.fill" : "trash").frame(width: 24, height: 26)
                }.disabled(protected).help(label).accessibilityLabel(label).accessibilityIdentifier("library-batch-delete")
            }
        }
        .buttonStyle(CalmButtonStyle()).font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 17).frame(height: 44)
        .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .padding(.bottom, 15)
    }

    private func open(_ targets: [LibraryItem]) {
        for target in targets { model.openLibraryCard(target.id) }
    }

    private func close(_ targets: [LibraryItem]) {
        for target in targets where target.isOpen { model.closeLibraryCard(target.id) }
    }

    private func trash(_ ids: Set<UUID>) {
        guard model.permitsCardDeletion(ids) else { protectedNotice = UUID(); return }
        let review = model.trashReview(ids)
        if review.policy(model.preferences) == .ask { pendingDeletion = (ids,review.scope); return }
        Task {
            guard model.trashReview(ids).scope == review.scope else { return }
            _ = await model.trashLibraryCards(ids)
        }
    }

    private func stamps(for ids: Set<UUID>) -> [UUID: Date] {
        var result = [UUID: Date]()
        for id in ids { result[id] = model.work.snapshot.trash?[id]?.date }
        return result
    }

    private func undo() {
        let latestOnly = toastID != nil
        toastID = nil
        while let batch = undoStack.popLast() {
            let ids = batch.compactMap { model.work.snapshot.trash?[$0.key]?.date == $0.value ? $0.key : nil }
            if !ids.isEmpty { model.restoreLibraryCards(Set(ids)); return }
            if latestOnly { return }
        }
    }

    private func toast(count: Int) -> some View {
        HStack(spacing: 12) {
            Text(model.userText("已将 \(count) 项移到回收站", "Moved \(count) to Trash"))
            Button(model.userText("撤销", "Undo"), action: undo)
                .buttonStyle(.borderless).accessibilityIdentifier("library-undo")
            Text("\(countdown)").monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.system(size: 12, weight: .medium)).padding(.horizontal, 17).frame(height: 44)
        .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .padding(.bottom, 15)
    }
}
