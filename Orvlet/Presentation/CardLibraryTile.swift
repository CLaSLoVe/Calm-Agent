import SwiftUI

struct CardLibraryTile: View {
    let model: AppModel
    let item: LibraryItem
    let grid: Bool
    let selected: Bool
    let catalog: Bool
    let activate: () -> Void
    let select: () -> Void
    let remove: () -> Void
    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme
    private var tint: Color { CalmVisualStyle.tint(model.accent, scheme: scheme) }
    private var showActions: Bool { hovered || selected }

    var body: some View {
        Group {
            if grid {
                VStack(spacing: 8) {
                    HStack(spacing: 4) {
                        if !item.trashed { trashButton }
                        title
                        if item.isOpen, let task = model.libraryQuickTask(item.id) { quickControl(task) }
                        if item.isOpen { closeButton }
                        if !item.trashed { favoriteButton }
                    }.padding(.horizontal, 2).frame(height: 26)
                    Color.clear.aspectRatio(340 / 206, contentMode: .fit).overlay { preview }
                }
            } else {
                HStack(spacing: 12) {
                    if !item.trashed { trashButton }
                    preview.frame(width: 76, height: 46)
                    VStack(alignment: .leading, spacing: 4) {
                        title
                        Text(verbatim: subtitle).foregroundStyle(.secondary).font(.system(size: 11)).lineLimit(1)
                    }
                    if item.isOpen, let task = model.libraryQuickTask(item.id) { quickControl(task) }
                    if item.isOpen {
                        closeButton
                    } else {
                        Button(item.trashed ? model.userText("恢复", "Restore") : model.userText("打开", "Open"),
                               action: activate).buttonStyle(.borderless).controlSize(.small)
                    }
                    if !item.trashed { favoriteButton }
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background {
                    RoundedRectangle(cornerRadius: 11).fill(model.accent)
                        .calmOpacity(selected ? 0.12 : hovered ? 0.065 : 0, reduced: model.motionReduced)
                }
                .overlay { outline(11, selected: selected) }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: activate)
        .onTapGesture(perform: select)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library-card-" + item.id.uuidString)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction(.default, activate)
    }

    private var subtitle: String {
        if item.trashed { return item.updated.formatted(date: .abbreviated, time: .shortened) }
        if !item.isOpen { return model.userText("已关闭", "Closed") }
        return item.detail.isEmpty ? model.userText("已打开", "Open") : item.detail
    }

    private var favoriteButton: some View {
        CardFavoriteButton(model: model, owner: item.id, identifier: "library-favorite-" + item.id.uuidString)
            .buttonStyle(CalmButtonStyle())
    }

    private var trashButton: some View {
        CardTrashButton(model: model, owner: item.id, identifier: "library-delete-" + item.id.uuidString, remove: remove)
    }

    private var title: some View {
        HStack(spacing: 6) {
            if item.isOpen {
                Circle().fill(tint).frame(width: 6, height: 6)
                    .accessibilityLabel(model.userText("已打开", "Open"))
            }
            Text(verbatim: item.title).font(.system(size: 13, weight: .medium, design: .rounded))
                .lineLimit(1).truncationMode(.middle)
            if !item.trashed {
                Button { model.promptLibraryRename(item.id) } label: {
                    Image(systemName: "pencil").font(.system(size: 12)).frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(CalmButtonStyle()).foregroundStyle(.secondary)
                .calmOpacity(showActions ? 1 : 0, reduced: model.motionReduced)
                .allowsHitTesting(showActions).accessibilityHidden(!showActions)
                .help(model.userText("重命名", "Rename"))
                .accessibilityLabel(model.userText("重命名", "Rename") + " " + item.title)
                .accessibilityIdentifier("library-rename-" + item.id.uuidString)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var preview: some View {
        let radius: CGFloat = grid ? 14 : 8
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return CardLibrarySnapshot(model: model, item: item, compact: !grid, catalog: catalog)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(scheme == .dark ? Color.white.opacity(0.065) : .white.opacity(0.93))
            .clipShape(shape)
            .overlay { outline(radius, selected: grid && selected) }
            .shadow(color: .black.opacity(grid ? 0.045 : 0.02), radius: 5, y: 2)
    }

    private func outline(_ radius: CGFloat, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return shape.strokeBorder(.primary.opacity(0.075), lineWidth: 0.6)
            .overlay {
                shape.strokeBorder(tint, lineWidth: 1.5)
                    .calmOpacity(selected ? 0.82 : hovered && grid ? 0.32 : 0, reduced: model.motionReduced)
            }
            .allowsHitTesting(false)
    }

    private var closeButton: some View {
        let name = model.userText("关闭", "Close") + " " + item.title
        return Button { model.closeLibraryCard(item.id) } label: {
            Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                .frame(width: 23, height: 23).contentShape(Rectangle())
        }
        .buttonStyle(CalmButtonStyle()).help(name).accessibilityLabel(name)
        .calmOpacity(showActions ? 1 : 0, reduced: model.motionReduced)
        .allowsHitTesting(showActions).accessibilityHidden(!showActions)
        .accessibilityIdentifier("library-close-" + item.id.uuidString)
    }

    @ViewBuilder private func quickControl(_ task: SideTask) -> some View {
        if task.kind == .timer && task.timerToolLauncher != true && (!task.finished || task.pendingTimerReminderID != nil) {
            TimerEntryQuickControl(model: model, entry: task).buttonStyle(CalmButtonStyle())
                .accessibilityIdentifier("library-toggle-" + item.id.uuidString)
        } else if task.isMediaTask && !model.externalBrowser {
            let name = (task.playing ? model.userText("暂停", "Pause") : model.userText("播放", "Play")) + " " + item.title
            Button {
                model.libraryUsed(task.id)
                model.taskRanking.record(task.id, .control)
                model.controlMedia(task.id, operation: "toggle")
            } label: {
                Image(systemName: task.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 11)).frame(width: 24, height: 26)
            }.buttonStyle(CalmButtonStyle()).help(name).accessibilityLabel(name)
        }
    }
}


private struct CardLibrarySnapshot: View {
    let model: AppModel
    let item: LibraryItem
    let compact: Bool
    let catalog: Bool
    private struct SnapshotKey: Equatable {
        let id: UUID
        let version: Date?
        let title: String
        let open: Bool
        let dark: Bool
        let trashed: Bool
        let active: Bool?
        let catalog: Bool
        let accent: String
    }
    @State private var image: NSImage?
    @State private var content: LibraryPreview?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let task = item.isOpen ? model.libraryQuickTask(item.id) : nil
        // Refresh when playback changes, never on every timer tick.
        let active: Bool? = task.flatMap {
            if $0.kind == .timer { return $0.deadline != nil }
            return $0.isMediaTask ? $0.playing : nil
        }
        GeometryReader { frame in
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                    .frame(width: frame.size.width, height: frame.size.height, alignment: .top)
                    .clipped()
            } else if let content {
                VStack(alignment: .leading, spacing: compact ? 2 : 10) {
                    Text(verbatim: content.heading).font(.system(size: compact ? 7 : 16, weight: .semibold))
                        .lineLimit(1)
                    Text(verbatim: content.text).font(.system(size: compact ? 6 : 14))
                        .lineSpacing(compact ? 1 : 4).lineLimit(compact ? 3 : 6).foregroundStyle(.secondary)
                }
                .padding(compact ? 4 : 17)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .accessibilityHidden(true)
        .task(id: SnapshotKey(id: item.id, version: model.libraryMetadata[item.id]?.previewDate,
                              title: item.title, open: item.isOpen, dark: scheme == .dark, trashed: item.trashed, active: active,
                              catalog: catalog, accent: model.settings.theme.hex)) {
            let renderer = (model.cardLibraryWindow as? CardLibraryWindow)?.previews
            if item.builtIn, catalog || (!item.isOpen && item.imageURL == nil && model.work.view(item.id) == nil),
               let project = InstalledProject.catalog.first(where: { $0.id == item.id }) {
                if catalog { image = nil }
                content = LibraryPreview(heading: item.title, text: "")
                let example = await renderer?.example(project, dark: scheme == .dark, accent: model.settings.theme.hex)
                if !Task.isCancelled { image = example }
                return
            }
            if active == nil, let url = item.imageURL, let saved = NSImage(contentsOf: url) { image = saved; return }
            let saved = model.libraryPreview(item)
            content = saved
            let rendered = await renderer?.image(saved, dark: scheme == .dark, accent: model.settings.theme.hex)
            if !Task.isCancelled { image = rendered }
        }
    }
}
