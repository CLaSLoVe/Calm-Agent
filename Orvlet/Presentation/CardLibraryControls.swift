import SwiftUI
import WebKit

/// The same stored flag drives both controls, including for closed projects.
struct CardFavoriteButton: View {
    @ObservedObject var model: AppModel
    let owner: UUID
    let identifier: String
    var showLock = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let saved = model.isFavoriteCard(owner)
        let action = model.favoriteActionLabel(removing: saved)
        Button {
            model.favoriteLibraryCards([owner], !model.isFavoriteCard(owner))
        } label: {
            Image(systemName: saved ? "star.fill" : "star")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(saved ? CalmVisualStyle.tint(model.accent, scheme: scheme) : Color.secondary)
                .frame(width: 24, height: 24)
                .overlay(alignment: .bottomTrailing) {
                    if showLock && saved {
                        Image(systemName: "lock.fill").font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(CalmVisualStyle.tint(model.accent, scheme: scheme))
                            .frame(width: 11, height: 11)
                            .background(CalmVisualStyle.windowFill(scheme), in: Circle())
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(CalmButtonStyle()).focusable(false)
        .help(model.favoriteActionHint(removing: saved)).accessibilityLabel(action)
        .accessibilityValue(saved ? model.userText("已收藏，删除保护已开启", "Favorite, protected") : model.userText("未收藏", "Not a favorite"))
        .accessibilityIdentifier(identifier)
    }
}

struct CardQuickActions: View {
    @ObservedObject var model: AppModel
    let owner: UUID
    let floating: Bool
    let pinned: Bool
    let pin: CardCommands.Action
    let revealed: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var motion = CalmMotionDriver()
    @State private var progress = 0.0

    var body: some View {
        // Reserve the same space throughout. At rest there are no hidden button targets.
        ZStack {
            if progress > 0 {
                buttons.offset(x: 28 * (1 - progress)).opacity(progress)
            }
        }
        .frame(width: 52, height: 24)
        .clipped()
        .allowsHitTesting(revealed)
        .accessibilityHidden(!revealed)
        .onChange(of: revealed, initial: true) { _, visible in
            let start = progress, end = visible ? 1.0 : 0
            // Reverse from the displayed position if the key changes mid-slide.
            motion.run(duration: model.motionReduced ? 0 : 0.18 * abs(end - start)) { [binding = $progress] t in
                binding.wrappedValue = start + (end - start) * t
            }
        }
        .onDisappear { motion.cancel() }
    }

    private var buttons: some View {
        let prefix = floating ? "floating-" : "attached-"
        return HStack(spacing: 4) {
            CardFavoriteButton(model: model, owner: owner, identifier: prefix + "favorite", showLock: true)
            Button(action: pin.perform) {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(pinned ? CalmVisualStyle.tint(model.accent, scheme: scheme) : Color.secondary)
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(CalmButtonStyle()).focusable(false)
            .help(pin.id).accessibilityLabel(pin.id).accessibilityIdentifier(prefix + "pin")
        }
    }
}

struct CardMoreMenu<Extra: View>: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    let pin: CardCommands.Action
    let showingCard: Bool
    @ViewBuilder var extra: () -> Extra
    @State private var originalVisible = false
    @State private var confirmingRemoval: UUID?

    var body: some View {
        let owner = model.capsuleOwner(task.id)
        let output = showingCard && task.rendersWorkflowText ? model.workflowOutput(for: task.id) : nil
        let label = model.userText("更多操作", "More actions")
        let commands = CardCommands(model: model, id: task.id, pinAction: pin, includeOriginal: false, showsDeletion: false)
        Menu {
            if output != nil {
                Button(model.userText("查看原文", "View original")) { originalVisible = true }
                    .accessibilityIdentifier("workflow-original")
            }
            extra()
            commands
            Divider()
            if model.isFavoriteCard(owner) {
                Label(model.favoriteProtectionLabel, systemImage: "lock.fill")
            } else if InstalledProject.ids.contains(owner) {
                Button(model.userText("删除预制卡片…", "Delete built-in card…"), role: .destructive) {
                    confirmingRemoval = owner
                }
            } else {
                Button(role: .destructive, action: commands.delete.perform) {
                    Label(model.deleteTaskLabel, systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: 22, height: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(model.userText("更多操作 · 按住 ⌘ 显示收藏和固定", "More actions · Hold ⌘ for favorite and pin"))
        .accessibilityLabel(label).accessibilityIdentifier("card-more")
        .popover(isPresented: $originalVisible) {
            if let output { WorkflowOriginalContent(model: model, task: task, output: output) }
        }
        .alert(model.userText("删除这张预制卡片？", "Delete this built-in card?"),
               isPresented: Binding(get: { confirmingRemoval != nil }, set: { if !$0 { confirmingRemoval = nil } }),
               presenting: confirmingRemoval) { target in
            Button(model.userText("取消", "Cancel"), role: .cancel) {}
            Button(model.userText("删除", "Delete"), role: .destructive) {
                Task { _ = await model.trashLibraryCards([target]) }
            }
        } message: { _ in Text(model.builtInRemovalWarning) }
    }
}

struct CardTrashButton: View {
    @ObservedObject var model: AppModel
    let owner: UUID
    let identifier: String
    let remove: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let protected = model.isFavoriteCard(owner)
        let label = protected ? model.favoriteProtectionHint :
            (InstalledProject.ids.contains(owner) ? model.userText("删除预制卡片…", "Delete built-in card…") : model.deleteTaskLabel)
        let icon = Image(systemName: protected ? "lock.fill" : "trash")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(protected ? CalmVisualStyle.tint(model.accent, scheme: scheme) : Color.secondary)
            .frame(width: 24, height: 24).contentShape(Rectangle())
        Group {
            if protected {
                icon.accessibilityElement(children: .ignore)
            } else {
                Button {
                    guard model.permitsCardDeletion([owner]) else { return }
                    remove()
                } label: { icon }
                .buttonStyle(CalmButtonStyle()).focusable(false)
            }
        }
        .help(label).accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

@MainActor
enum CardDeleteKey {
    // A document owns its shortcuts, including custom editors and canvas applications.
    static func matches(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard event.type == .keyDown, event.keyCode == 51 || event.keyCode == 117,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              event.window === window, window.attachedSheet == nil, !event.isARepeat else { return false }
        var view = window.firstResponder as? NSView
        while let current = view {
            if current is NSText || current is NSTextField || current is WKWebView || current is NSTextInputClient {
                return false
            }
            view = current.superview
        }
        return true
    }
}

extension AppModel {
    func handleCardDelete(in window: NSWindow, shell: NSWindow) -> Bool {
        let id: UUID
        if window === shell {
            guard !collapsed, !taskShelfVisible, !showingWeb, visibleHandoff == nil,
                  let card = selectedSideTask, card.id == selectedTaskID else { return false }
            id = card.id
        } else {
            guard let target = detachedIDs.first(where: { floatingWindows.panel(for: $0) === window }),
                  sideTasks.first(where: { $0.id == target })?.opensSourceByDefault == false else { return false }
            id = target
        }
        let owner = capsuleOwner(id)
        guard !InstalledProject.ids.contains(owner) else { return false }
        scheduleCardTrash(id, owner: owner)
        return true
    }
}
