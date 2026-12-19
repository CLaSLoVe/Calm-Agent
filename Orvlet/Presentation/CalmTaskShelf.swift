import SwiftUI

struct CalmTaskShelf: View {
    @ObservedObject var model: AppModel
    var hasToolbar = false
    @State private var hovered: UUID?
    @State private var dragged: UUID?
    @State private var insertion: (id: UUID, after: Bool)?

    var body: some View {
        let rows = model.quickTasks
        VStack(spacing: 6) {
            if model.compactRailTucked {
                HStack { Spacer(); PinnedTasksButton(model: model) }.frame(height: 26)
            }
            if let error = model.lastActionError {
                Text(verbatim: error).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
            if rows.isEmpty {
                Text(model.userText("暂无活动窗口", "No active windows"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 26)
                    .accessibilityIdentifier("shelf-empty")
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(rows) { task in
                            if let countdown = model.pendingCardTrash[task.id] {
                                TaskTrashUndoButton(model: model, task: task, countdown: countdown)
                                    .frame(height: 42)
                                    .background(.primary.opacity(0.026), in: RoundedRectangle(cornerRadius: 10))
                                    .accessibilityIdentifier("shelf-trash-undo-" + task.id.uuidString)
                            } else {
                                row(task)
                                    .opacity(dragged == task.id ? 0.45 : 1)
                                    .overlay(alignment: insertion?.after == true ? .bottom : .top) {
                                        if insertion?.id == task.id {
                                            Capsule().fill(model.accent).frame(height: 2).padding(.horizontal, 6)
                                                .allowsHitTesting(false)
                                        }
                                    }
                            }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            HStack(spacing: 6) {
                Button {
                    model.taskShelfVisible = false
                    model.showCardLibrary()
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "square.grid.2x2").frame(width: 20)
                        Text(model.userText("全部卡片", "All Cards"))
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium))
                    }.padding(.leading, 10).frame(height: 28).contentShape(Rectangle())
                }
                .accessibilityIdentifier("shelf-all-cards")
                if !hasToolbar {
                    shortcuts
                }
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            .padding(.trailing, 6)
        }
        .buttonStyle(CalmButtonStyle()).padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onExitCommand { model.taskShelfVisible = false }
    }

    @ViewBuilder private var shortcuts: some View {
        if model.hasUnreadReply {
            Button { model.openLatestUnreadReply() } label: {
                Image(systemName: "bubble.left.fill").foregroundStyle(model.accent)
                    .frame(width: 30, height: 28).contentShape(Rectangle())
            }
            .help(model.userText("查看未读回复","Read latest reply"))
            .accessibilityLabel(model.userText("查看未读回复","Read latest reply"))
            .accessibilityIdentifier("shelf-unread")
        } else {
            Button {
                model.taskShelfVisible = false
                model.openTaskHistory()
            } label: {
                Image(systemName: "bubble.left").frame(width: 30, height: 28).contentShape(Rectangle())
            }
            .help(model.userText("对话历史","Chat history"))
            .accessibilityLabel(model.userText("对话历史","Chat history"))
            .accessibilityIdentifier("shelf-chat")
        }
        Button { model.openNewTask() } label: {
            Image(systemName: "plus").frame(width: 30, height: 28).contentShape(Rectangle())
        }
        .help(model.userText("新建任务", "New task"))
        .accessibilityLabel(model.userText("新建任务", "New task"))
        .accessibilityIdentifier("shelf-add").disabled(model.commandThinking)
    }

    private func row(_ task: SideTask) -> some View {
        let timer = task.kind == .timer ? model.primaryTimer(in: model.windowOwner(for: task.id)) : nil
        let name = timer == nil ? (model.libraryMetadata[task.id]?.name ?? task.title) : model.userText("计时器", "Timer")
        let status = timer.map { entry in
            entry.timerSubject + " · " + (entry.finished ? model.userText("已结束", "Finished")
                : entry.deadline == nil ? model.userText("已暂停", "Paused") : entry.state["remaining"] ?? "")
        } ?? model.cardEditStatus(task.id)?.label(model) ?? model.taskActivity(task)?.label ?? (task.status.isEmpty ? task.detail : task.status)
        let commands = CardCommands(model: model, id: task.id)
        return HStack(spacing: 6) {
            HStack(spacing: 7) {
                ZStack {
                    TaskActivityGlyph(model: model, task: task)
                        .calmOpacity(hovered == task.id ? 0 : 1, reduced: model.motionReduced)
                    Image(systemName: "line.3.horizontal").font(.system(size: 11)).foregroundStyle(.secondary)
                        .calmOpacity(hovered == task.id ? 1 : 0, reduced: model.motionReduced)
                        .accessibilityHidden(true)
                }.frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: name).font(.system(size: 12)).lineLimit(1)
                    if !status.isEmpty {
                        Text(verbatim: status).font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if model.windowOwner(for: task.id) != nil {
                    Image(systemName: "macwindow").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            .frame(maxHeight: .infinity).contentShape(Rectangle())
            .overlay {
                WindowDragArea(cardCommands: commands, onClick: { open(task.id) },
                    onDoubleClick: { model.openTaskFromDoubleClick(task.id) }, delaySingleClick: model.libraryHasOriginal(task.id),
                    allowsWindowDrag: false, onOutsideDrop: model.outsideDropHandler(for: task.id), taskID: task.id,
                    taskPreview: model.dragAppearance(task.id), dragging: { active in
                        dragged = active ? task.id : nil
                        if !active { insertion = nil }
                    }, dragPosition: { point in insertion = target(task.id, at: point) })
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("shelf-row-" + task.id.uuidString)
            .accessibilityAction { open(task.id) }
            if let timer, !timer.finished || timer.pendingTimerReminderID != nil {
                TimerEntryQuickControl(model: model, entry: timer).accessibilityIdentifier("shelf-toggle-" + timer.id.uuidString)
            } else if task.isMediaTask && !model.externalBrowser {
                Button {
                    model.libraryUsed(task.id)
                    model.taskRanking.record(task.id, .control)
                    model.controlMedia(task.id, operation: "toggle")
                } label: {
                    Image(systemName: task.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 11)).frame(width: 24, height: 28)
                }
                .accessibilityLabel((task.playing ? model.userText("暂停", "Pause") : model.userText("播放", "Play")) + " " + name)
            }
        }
        .padding(.horizontal, 9).frame(height: 42)
        .background {
            RoundedRectangle(cornerRadius: 10).fill(.primary)
                .calmOpacity(hovered == task.id ? 0.055 : 0.026, reduced: model.motionReduced)
        }
        .background {
            TaskDragSourceMarker(id: task.id) { point in
                guard let target = target(task.id, at: point) else { return false }
                model.moveQuickTask(task.id, to: target.id)
                return true
            }
        }
        .onHover { if $0 { hovered = task.id } else if hovered == task.id { hovered = nil } }
        .contextMenu { commands }
    }

    private func open(_ id: UUID) {
        model.taskRanking.record(id, .open)
        if model.selectTask(id, expanded: true) { model.taskShelfVisible = false }
    }

    private func target(_ id: UUID, at point: CGPoint) -> (id: UUID, after: Bool)? {
        let rows = model.quickTasks
        let shift = Int(floor((point.y + 2) / 46))
        guard shift != 0, let index = rows.firstIndex(where: { $0.id == id }),
              rows.indices.contains(index + shift) else { return nil }
        return (rows[index + shift].id, shift > 0)
    }
}
