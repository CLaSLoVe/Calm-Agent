import SwiftUI

struct EdgeStripRow: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    let mark: String?
    let edge: CapsuleEdge
    let size: CGSize
    @ObservedObject var signal: ProjectActivity
    @Binding var insertion: (id: UUID, after: Bool)?
    @Environment(\.colorScheme) private var scheme
    private var hovered: Bool { model.edgeHoveredID == task.id }
    @State private var hoveringToggle = false
    static let inactive = ProjectActivity()

    private var full: Bool { model.edgeRevealed || model.edgeShowsFull(task) }
    private var tint: Color { CalmVisualStyle.tint(model.accent, scheme: scheme) }
    private var title: String { model.libraryMetadata[task.id]?.name ?? task.title }
    private var timer: SideTask? { task.kind == .timer ? model.primaryTimerEntry : nil }
    private var media: Bool { task.isMediaTask && !model.externalBrowser }
    private var shortcut: CapsuleAction? {
        task.kind == .web && model.externalBrowser ? nil : task.capsuleAction
    }
    private var directWidth: CGFloat {
        if task.terminalLabel != nil || media || signal.canToggle { return 24 }
        if let timer, !timer.finished || timer.pendingTimerReminderID != nil { return 24 }
        return shortcut?.buttonWidth ?? 0
    }
    private var labelWidth: CGFloat {
        if !edge.vertical { return size.width - 8 }
        return 82 - (directWidth == 0 ? 0 : directWidth + 4)
    }
    private var selected: Bool { model.taskClickWillCollapse(task.id) }
    private var canChoose: Bool { task.terminalLabel == nil && model.pendingCardTrash[task.id] == nil }
    private var choiceLabel: String {
        model.edgeShowsFull(task) ? model.userText("只显示图标", "Show icon only") : model.userText("完整显示", "Show full capsule")
    }
    private var toggleVisible: Bool {
        canChoose && model.edgeRevealed && model.draggingTaskID == nil && hovered
    }

    var body: some View {
        let extra = edge.vertical && model.edgeRevealed ? EdgeStripLayout.toggleWidth : 0
        ZStack(alignment: .topLeading) {
            capsule.offset(x: edge == .right ? extra : 0)
            if toggleVisible {
                toggle
                    .offset(x: edge.vertical ? (edge == .left ? size.width : 0) : size.width - EdgeStripLayout.toggleWidth,
                            y: edge == .bottom ? size.height - EdgeStripLayout.tab : 0)
            }
        }
        .frame(width: size.width + extra, height: size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .offset(x: edge == .right ? -extra : 0)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private var capsule: some View {
        ZStack(alignment: .topLeading) {
            if let countdown = model.pendingCardTrash[task.id] {
                TaskTrashUndoButton(model: model, task: task, countdown: countdown)
                    .accessibilityIdentifier("capsule-trash-undo-" + task.id.uuidString)
            } else {
                face
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
                    .clipped()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                bodyTarget
                if full && directWidth > 0 {
                    control
                        .frame(width: directWidth, height: 28)
                        .position(controlCenter)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background {
            edge.outline(radius: 10).fill(CalmVisualStyle.windowFill(scheme))
                .overlay {
                    edge.outline(radius: 10).fill(tint.opacity(selected ? 0.12 : 0))
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.white.opacity(scheme == .light ? (hovered ? 1 : 0.72) : (hovered ? 0.12 : 0.065)))
                        .shadow(color: Color.black.opacity(0.08), radius: 3, y: 1)
                        .calmOpacity(model.edgeRevealed && !selected ? 1 : 0, reduced: model.motionReduced)
                }
        }
        .overlay {
            if model.pendingCardTrash[task.id] == nil, let event = model.compactAttention(for: task) {
                CapsuleAttentionEdge(event: event, reducedMotion: model.motionReduced, accent: model.accent)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .background { ProjectSurface(model: model, id: task.id, capsule: true) }
        .springDestination(model,task:task)
        .background {
            TaskDragSourceMarker(id: task.id) { point in
                guard let slot = destination(point) else { return false }
                model.moveQuickTask(task.id, to: slot.id)
                return true
            }
        }
        .opacity(model.draggingTaskID == task.id ? 0.35 : 1)
        .contextMenu {
            if model.pendingCardTrash[task.id] == nil { CardCommands(model: model, id: task.id) }
        }
    }

    private var bodyTarget: some View {
        let open = { if task.terminalLabel != nil { model.openTaskConversation(task.id) } else { model.toggleTaskPresentation(task.id) } }
        return WindowDragArea(cardCommands: CardCommands(model: model, id: task.id),
            onClick: open, onDoubleClick: model.capsuleDoubleClick(task.id),
            delaySingleClick: selected, allowsWindowDrag: false,
            onOutsideDrop: model.outsideDropHandler(for: task.id), taskID: task.id,
            taskPreview: model.dragAppearance(task.id), dragging: { active in
                model.draggingTaskID = active ? task.id : nil
                if !active { insertion = nil }
            }, dragPosition: { insertion = destination($0) }, edge: edge)
            .frame(width: size.width, height: size.height)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityIdentifier("edge-open-" + task.id.uuidString)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open() }
            .accessibilityActions {
                if canChoose { Button(choiceLabel) { model.toggleEdgeCard(task.id) } }
            }
            .help(title)
    }

    private func destination(_ point: CGPoint) -> (id: UUID, after: Bool)? {
        let rows = model.edgeStrip.rows
        guard let source = rows[task.id] else { return nil }
        let position = edge.vertical ? source.minY + point.y : source.minX + point.x
        guard let target = rows.first(where: { _, rect in
            let span = edge.vertical ? rect.minY...rect.maxY : rect.minX...rect.maxX
            return position >= span.lowerBound - 2 && position < span.upperBound + 2
        }), target.key != task.id, model.pendingCardTrash[target.key] == nil else { return nil }
        return (target.key, position > (edge.vertical ? source.midY : source.midX))
    }

    private var glyphCenter: CGPoint {
        CGPoint(x: edge.vertical ? (edge == .left ? 15 : size.width - 15) : max(size.width / 2, directWidth + 14),
                y: edge.vertical ? size.height / 2 : (edge == .top ? 15 : size.height - 15))
    }

    private var controlCenter: CGPoint {
        if !edge.vertical { return CGPoint(x: directWidth / 2 + 2, y: glyphCenter.y) }
        let inset = directWidth / 2 + 5
        return CGPoint(x: edge == .left ? size.width - inset : inset, y: size.height / 2)
    }

    private var textCenter: CGPoint {
        if !edge.vertical { return CGPoint(x: size.width / 2, y: edge == .top ? 45 : 19) }
        return CGPoint(x: edge == .left ? 32 + labelWidth / 2 : size.width - 32 - labelWidth / 2, y: size.height / 2)
    }

    private var face: some View {
        ZStack(alignment: .topLeading) {
            glyph.position(glyphCenter)
            label
                .frame(width: labelWidth, height: 28)
                .calmOpacity(full ? 1 : 0, reduced: model.motionReduced)
                .position(textCenter)
        }
    }

    private var glyph: some View {
        let symbol = task.isMediaTask ? "waveform" : task.symbol
        let activity = model.taskActivity(task)?.statusSymbol
        let running = signal.phase == .running || (task.runtimeState?.phase == .running && task.taskSurface?.runtime != nil)
        return Group {
            if let mark, activity == nil {
                Text(verbatim: mark).font(.system(size: 12, weight: .semibold, design: .rounded))
            } else {
                Image(systemName: activity ?? symbol).font(.system(size: 11, weight: .medium))
            }
        }
        .foregroundStyle(tint)
        .frame(width: 20, height: 20)
        .background(model.accent.opacity(model.edgeRevealed ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .bottomTrailing) {
            if running { Circle().fill(tint).frame(width: 4, height: 4) }
        }
    }

    @ViewBuilder private var label: some View {
        if let timer {
            nativeLabel(timer.timerSubject, timer.finished ? model.userText("已结束", "Finished") : timer.state["remaining"])
        } else if task.terminalLabel != nil {
            nativeLabel(title, task.status)
        } else if let run = model.preparingRun(for: task), shortcut == nil {
            nativeLabel(title, model.cardEditStatus(task.id)?.label(model) ?? model.taskActivity(task)?.label ?? run.preparationLabel)
        } else if task.attachmentCollection == true || task.scratchpad != nil || task.reading != nil {
            nativeLabel(title, task.attachmentCollection == true ? model.attachmentCountLabel(task.id) : task.status)
        } else if signal !== Self.inactive {
            nativeLabel(title, signal.reading.isEmpty ? (signal.phase == .running ? "Running" : "Paused") : signal.reading)
        } else if task.customCompact == true || shortcut != nil || (!media && (task.markup ?? task.plan?.markup)?.compactHTML.isEmpty == false) {
            HTMLCardView(markup: task.presentation, compact: true, state: task.state, allowedActions: task.allowedActions,
                         appearance: model.settings.appearance, accent: model.settings.theme.hex,
                         reduceMotion: model.motionReduced, compactHasGlyph: false, action: { _, _ in })
        } else {
            nativeLabel(title, nil)
        }
    }

    private func nativeLabel(_ name: String, _ value: String?) -> some View {
        let alignment: HorizontalAlignment = edge.vertical ? (edge == .right ? .trailing : .leading) : .center
        return VStack(alignment: alignment, spacing: 1) {
            Text(verbatim: name).font(.system(size: 11, weight: .medium, design: .rounded)).truncationMode(.middle)
            if let value, !value.isEmpty {
                Text(verbatim: value).font(.system(size: 9)).monospacedDigit().foregroundStyle(.secondary)
            }
        }.lineLimit(1).frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
    }

    @ViewBuilder private var control: some View {
        Group {
            if task.terminalLabel != nil {
                Button { model.closeTaskTool(task.id) } label: {
                    Image(systemName: "checkmark").frame(width: 24, height: 28)
                }.accessibilityLabel("Acknowledge and close " + title)
            } else if let timer {
                TimerEntryQuickControl(model: model, entry: timer)
            } else if signal.canToggle || media {
                let playing = signal.canToggle ? signal.phase == .running : task.playing
                let name = (playing ? model.userText("暂停", "Pause") : model.userText("播放", "Play")) + " " + title
                Button {
                    if signal.canToggle { signal.toggle?() } else { model.toggleCapsuleMedia(task) }
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 9, weight: .semibold)).frame(width: 24, height: 28)
                }.help(name).accessibilityLabel(name)
                    .accessibilityIdentifier("edge-toggle-" + task.id.uuidString)
            } else if let shortcut {
                CapsuleActionButton(model: model, task: task, action: shortcut)
            }
        }.buttonStyle(WindowDragButtonStyle(allowsWindowDrag: false))
    }

    private var toggle: some View {
        let show = !model.edgeShowsFull(task)
        return Button { model.toggleEdgeCard(task.id) } label: {
            Image(systemName: edge.chevron)
                .rotationEffect(.degrees(show ? 0 : 180))
                .animation(CalmMotion.response(reduced: model.motionReduced), value: show)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(hoveringToggle || !show ? tint : Color.secondary)
                .frame(width: EdgeStripLayout.toggleWidth, height: edge.vertical ? size.height : EdgeStripLayout.tab)
        }.buttonStyle(WindowDragButtonStyle(allowsWindowDrag: false))
            .help(choiceLabel).accessibilityLabel(choiceLabel + " · " + title)
            .accessibilityIdentifier("edge-display-" + task.id.uuidString)
            .onHover { hoveringToggle = $0 }
            .transition(.opacity)
    }
}
