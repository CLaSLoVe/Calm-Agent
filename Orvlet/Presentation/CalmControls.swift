import SwiftUI

struct CalmMediaControl: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    var body: some View {
        HStack(spacing: 6) {
            Button {
                model.toggleTaskPresentation(task.id)
            } label: {
                HStack(spacing: 6) {
                    TaskActivityGlyph(model: model, task: task, symbol: "waveform")
                    Text(task.title).font(.system(size: 11, weight: .medium, design: .rounded)).lineLimit(1).frame(
                        width: 52, alignment: .leading)
                }.frame(width: 78, height: 28)
            }.buttonStyle(TaskCardButtonStyle(model: model, id: task.id, opensTask: true)).help(task.title)
                .accessibilityLabel(
                    "Open " + task.title)
            Button {
                model.presentationMemory.used(task, in: .capsule)
                model.taskRanking.record(task.id, .control)
                model.controlMedia(task.id, operation: "toggle")
            } label: {
                Image(systemName: task.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 9, weight: .semibold)).frame(width: 24, height: 28)
            }.buttonStyle(TaskCardButtonStyle(model: model, id: task.id)).help(
                (task.playing ? "Pause " : "Play ") + task.title
            )
            .accessibilityLabel((task.playing ? "Pause " : "Play ") + task.title)
        }.frame(width: 108, height: 28)
    }
}

struct CalmTimerControl: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    var body: some View {
        let entry = model.primaryTimerEntry
        let actionable = entry.map { !$0.finished || $0.pendingTimerReminderID != nil } ?? false
        HStack(spacing: 6) {
            Button {
                model.toggleTaskPresentation(task.id)
            } label: {
                HStack(spacing: 6) {
                    TaskActivityGlyph(model: model, task: task, symbol: "timer")
                    if let entry, actionable {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(entry.timerSubject).font(.system(size: 9, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary).lineLimit(1)
                            Text(entry.finished ? "Time is up" : entry.state["remaining"] ?? "")
                                .font(.system(size: 11, weight: .semibold, design: .rounded)).monospacedDigit().lineLimit(1)
                        }.frame(width: 52, alignment: .leading)
                    } else {
                        Text("Timer").font(.system(size: 11, weight: .medium, design: .rounded))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.frame(width: actionable ? 78 : 108, height: 28)
            }.buttonStyle(TaskCardButtonStyle(model: model, id: task.id, opensTask: true))
                .help("Open Timer").accessibilityLabel("Open Timer")
            if let entry, actionable {
                TimerEntryQuickControl(model: model, entry: entry)
                    .buttonStyle(TaskCardButtonStyle(model: model, id: task.id))
            }
        }.frame(width: 108, height: 28)
    }
}

struct TimerEntryQuickControl: View {
    @ObservedObject var model: AppModel
    let entry: SideTask
    var body: some View {
        let ringing = entry.pendingTimerReminderID != nil
        let label = (ringing ? "Acknowledge" : entry.state["toggleLabel"] ?? "Pause") + " " + entry.timerSubject
        Button {
            model.libraryUsed(entry.id)
            model.presentationMemory.used(entry, in: .capsule)
            model.taskRanking.record(entry.id, .control)
            if ringing { model.acknowledgeTimerFromTool(entry.id) }
            else { model.timerAction(entry.id, action: "toggle") }
        } label: {
            Image(systemName: ringing ? "checkmark" : entry.deadline == nil ? "play.fill" : "pause.fill")
                .font(.system(size: 10, weight: .semibold)).frame(width: 24, height: 28)
        }.help(label).accessibilityLabel(label)
    }
}

private struct CapsuleActionButton: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    let action: CapsuleAction

    var body: some View {
        Button {
            model.presentationMemory.used(task, in: .capsule)
            model.cardAction(task.id, action: action.id, value: nil, fromCapsule: true)
        } label: {
            Text(action.label)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .frame(width: action.buttonWidth, height: 22)
                .background(model.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 7))
                .frame(height: 28)
        }
        .help(task.title + ", " + action.label)
        .accessibilityLabel(task.title + ", " + action.label)
        .accessibilityIdentifier("capsule-action-" + task.id.uuidString)
    }
}

struct CapsuleAttentionEdge: View {
    let event: CapsuleAttention
    let reducedMotion: Bool
    let accent: Color
    var radius: CGFloat = 10
    var ongoing = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let strength = event.intensity.edgeStrength
        if reducedMotion {
            outline.strokeBorder(accent.opacity(min(1, 0.76 * strength)), lineWidth: 1.4 * strength)
        } else {
            TimelineView(.animation(minimumInterval: ongoing ? 1.0 / 30 : nil)) { clock in
                let elapsed = max(0, clock.date.timeIntervalSince(event.started))
                let t = min(1, elapsed / CapsuleAttention.duration)
                let rise = min(1, t / 0.14)
                let fall = min(1, (1 - t) / 0.33)
                let opacity = ongoing ? 0.78 : rise * rise * (3 - 2 * rise) * fall * fall * (3 - 2 * fall)
                let rotation = ongoing ? elapsed.truncatingRemainder(dividingBy: 5) * 72 : 330 * t
                let start = Angle.degrees(158 + rotation)
                let cyan = Color(red: 0.10, green: 0.81, blue: 0.94)
                let violet = Color(red: 0.56, green: 0.36, blue: 1.00)
                let rose = Color(red: 0.99, green: 0.32, blue: 0.69)
                let spectrum = AngularGradient(stops: [
                    .init(color: rose.opacity(0.08), location: 0),
                    .init(color: rose.opacity(0.84), location: 0.22),
                    .init(color: violet, location: 0.42),
                    .init(color: cyan, location: 0.63),
                    .init(color: Color(red: 0.77, green: 0.98, blue: 1), location: 0.69),
                    .init(color: cyan.opacity(0.16), location: 0.76),
                    .init(color: rose.opacity(0.08), location: 1),
                ], center: .center, startAngle: start, endAngle: start + .degrees(360))
                ZStack {
                    outline.strokeBorder(spectrum, lineWidth: 2.8 * strength)
                        .blur(radius: 2.1).opacity(scheme == .dark ? 0.66 : 0.48)
                    outline.strokeBorder(spectrum, lineWidth: (scheme == .dark ? 1.2 : 1.45) * strength)
                }.opacity(opacity)
            }
        }
    }
}

struct TrashUndoLabel: View {
    let undo: String
    let deadline: Date

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "trash").foregroundStyle(.secondary)
            Text(undo)
            TimelineView(.periodic(from: deadline.addingTimeInterval(-3), by: 1)) { tick in
                Text(String(max(1, Int(ceil(deadline.timeIntervalSince(tick.date))))))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 10, weight: .medium, design: .rounded))
    }
}

struct TaskTrashUndoButton: View {
    let model: AppModel
    let task: SideTask
    let countdown: CardTrashCountdown
    @Environment(\.colorScheme) private var scheme

    private var title: String {
        task.kind == .timer ? task.timerSubject : task.title
    }

    var body: some View {
        let tint = CalmVisualStyle.tint(model.accent, scheme: scheme)
        Button {
            model.undoCardTrash(task.id, countdown: countdown)
        } label: {
            HStack(spacing: 7) {
                if let deadline = countdown.deadline {
                    TimelineView(.periodic(from: deadline.addingTimeInterval(-3), by: model.motionReduced ? 1 : 1.0 / 24)) { tick in
                        let remaining = min(3, max(0, deadline.timeIntervalSince(tick.date)))
                        ZStack {
                            Circle().stroke(tint.opacity(0.14), lineWidth: 1.6)
                            Circle().trim(from: 0, to: remaining / 3)
                                .stroke(tint, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            Text(String(max(1, Int(ceil(remaining))))).monospacedDigit()
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                        }
                    }
                    .frame(width: 22, height: 22)
                } else {
                    Image(systemName: task.symbol).foregroundStyle(tint).frame(width: 22, height: 22)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1).font(.system(size: 9.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.uturn.backward").font(.system(size: 9, weight: .semibold))
                        Text(model.userText("撤销", "Undo")).font(.system(size: 11, weight: .semibold, design: .rounded))
                    }
                    .foregroundStyle(tint)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .animation(CalmMotion.response(reduced: model.motionReduced), value: countdown.deadline != nil)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.userText("撤销移入回收站", "Undo Move to Trash") + " " + title)
    }
}

struct CalmTaskControl: View {
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var model: AppModel
    let task: SideTask
    private var shortcut: CapsuleAction? {
        if task.kind == .web, model.externalBrowser { return nil }
        return task.capsuleAction
    }
    var body: some View {
        Group {
            if let countdown = model.pendingCardTrash[task.id] {
                TaskTrashUndoButton(model: model, task: task, countdown: countdown)
                    .frame(width: CalmVisualStyle.rowWidth, height: CalmVisualStyle.rowHeight)
                    .accessibilityIdentifier("capsule-trash-undo-" + task.id.uuidString)
            } else if task.kind == .timer {
                CalmTimerControl(model: model, task: task)
            } else if let label = task.terminalLabel {
                HStack(spacing: 4) {
                    Button {
                        model.openTaskConversation(task.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(task.title).font(.system(size: 10, weight: .medium)).lineLimit(1)
                            Text(task.status).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1)
                        }.frame(width: 78, height: 28, alignment: .leading)
                    }.buttonStyle(TaskCardButtonStyle(model: model, id: task.id)).help(label)
                    Button {
                        model.closeTaskTool(task.id)
                    } label: {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).frame(
                            width: 24, height: 28
                        )
                        .background {
                            Circle().trim(from: 0, to: max(0, min(1, (task.expires?.timeIntervalSinceNow ?? 0) / 10)))
                                .stroke(model.accent.opacity(0.4), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                                .rotationEffect(.degrees(-90)).frame(width: 23, height: 23)
                        }
                    }.buttonStyle(.plain).accessibilityLabel("Acknowledge and close " + task.title)
                }.frame(width: 108, height: 28)
            } else if shortcut == nil, let run = model.preparingRun(for: task) {
                let label = model.cardEditStatus(task.id)?.label(model) ?? model.taskActivity(task)?.label ?? run.preparationLabel
                Button {
                    if task.id == run.context?.placeholderID {
                        model.openTaskConversation(task.id)
                    } else {
                        model.toggleTaskPresentation(task.id)
                    }
                } label: {
                    HStack(spacing: 6) {
                        TaskActivityGlyph(model: model, task: task, symbol: "hourglass")
                        VStack(alignment: .leading, spacing: 1) {
                            Text(task.title).font(.system(size: 10, weight: .medium, design: .rounded)).lineLimit(1)
                            Text(label).font(
                                .system(size: 9, weight: .medium, design: .rounded)
                            ).foregroundStyle(.secondary).lineLimit(1)
                        }.frame(width: 82, alignment: .leading)
                    }.frame(width: 108, height: 28)
                }.buttonStyle(TaskCardButtonStyle(model: model, id: task.id, opensTask: true)).help(
                    task.title + ", " + label)
            } else if task.reading != nil || task.scratchpad != nil || task.attachmentCollection == true {
                Button { model.toggleTaskPresentation(task.id) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(task.title).font(.system(size: 11, weight: .medium)).truncationMode(.middle)
                        Text(task.attachmentCollection == true ? model.attachmentCountLabel(task.id) : task.status)
                            .font(.system(size: 9)).foregroundStyle(.secondary)
                    }.lineLimit(1).frame(width: 108, height: 28, alignment: .leading)
                }.buttonStyle(TaskCardButtonStyle(model: model, id: task.id, opensTask: true))
            } else if let activity = model.projectActivities[task.id] {
                ProjectActivityControl(model:model, task:task, signal:activity)
            } else if task.customCompact == true || shortcut != nil {
                HStack(spacing: 6) {
                    HTMLCardView(
                        markup: task.presentation, compact: true, state: task.state,
                        allowedActions: task.allowedActions,
                        appearance: model.settings.appearance, accent: model.settings.theme.hex,
                        reduceMotion: model.motionReduced, compactHasGlyph: shortcut == nil || task.isMediaTask, action: { _, _ in }
                    )
                    .frame(width: task.isMediaTask ? 78 : shortcut?.textWidth ?? 108, height: 28)
                    .overlay(alignment: .leading) {
                        if shortcut == nil || task.isMediaTask { TaskActivityGlyph(model: model, task: task).allowsHitTesting(false) }
                    }
                    .overlay {
                        WindowDragArea(
                            onClick: { model.toggleTaskPresentation(task.id) },
                            onDoubleClick: { model.openTaskFromDoubleClick(task.id) },
                            delaySingleClick: model.taskClickWillCollapse(task.id),
                            onOutsideDrop: model.outsideDropHandler(for: task.id), taskID: task.id,
                            taskPreview: model.dragAppearance(task.id),
                            dragging: { model.draggingTaskID = $0 ? task.id : nil })
                    }
                    .accessibilityLabel(task.title)
                    if task.isMediaTask {
                        Button {
                            model.presentationMemory.used(task, in: .capsule)
                            model.taskRanking.record(task.id, .control)
                            model.controlMedia(task.id, operation: "toggle")
                        } label: {
                            Image(systemName: task.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 9, weight: .semibold)).frame(width: 24, height: 28)
                        }.buttonStyle(TaskCardButtonStyle(model: model, id: task.id)).accessibilityLabel(
                            (task.state["toggleLabel"] ?? "Toggle") + " " + task.title)
                    } else if let shortcut {
                        CapsuleActionButton(model: model, task: task, action: shortcut)
                            .buttonStyle(TaskCardButtonStyle(model: model, id: task.id))
                    }
                }.frame(width: 108, height: 28)
            } else if model.quickMediaTasks.contains(where: { $0.id == task.id }) {
                CalmMediaControl(model: model, task: task)
            } else if let markup = task.markup ?? task.plan?.markup, !markup.compactHTML.isEmpty {
                HTMLCardView(
                    markup: markup, compact: true, state: task.state, allowedActions: task.allowedActions,
                    appearance: model.settings.appearance, accent: model.settings.theme.hex,
                    reduceMotion: model.motionReduced, action: { _, _ in }
                )
                .frame(width: 108, height: 28)
                .overlay(alignment: .leading) { TaskActivityGlyph(model: model, task: task).allowsHitTesting(false) }
                .overlay {
                    WindowDragArea(
                        onClick: { model.toggleTaskPresentation(task.id) },
                        onDoubleClick: { model.openTaskFromDoubleClick(task.id) },
                        delaySingleClick: model.taskClickWillCollapse(task.id),
                        onOutsideDrop: model.outsideDropHandler(for: task.id),
                        taskID: task.id, taskPreview: model.dragAppearance(task.id),
                        dragging: { model.draggingTaskID = $0 ? task.id : nil })
                }
                .accessibilityLabel(task.title).help(task.title)
            } else {
                Button {
                    model.toggleTaskPresentation(task.id)
                } label: {
                    HStack(spacing: 6) {
                        TaskActivityGlyph(model: model, task: task)
                        Text(task.title).font(.system(size: 11, weight: .medium, design: .rounded)).lineLimit(1).frame(
                            maxWidth: .infinity, alignment: .leading)
                    }.frame(width: 108, height: 28)
                }.buttonStyle(TaskCardButtonStyle(model: model, id: task.id, opensTask: true)).help(task.title)
                    .accessibilityLabel(
                        "Open " + task.title)
            }
        }.frame(width: 120, height: 34)
            .background {
                RoundedRectangle(cornerRadius: 10).fill(
                    scheme == .dark
                        ? Color.white.opacity(hovering ? 0.10 : 0.055) : Color.white.opacity(hovering ? 0.98 : 0.76)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10).strokeBorder(
                        scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.95), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(scheme == .dark ? 0.08 : 0.035), radius: 2, y: 1)
            }
            .overlay {
                if model.pendingCardTrash[task.id] == nil, let event = model.compactAttention(for: task) {
                    CapsuleAttentionEdge(event: event, reducedMotion: model.motionReduced, accent: model.accent)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .overlay(alignment:.leading) {
                if task.runtimeState?.phase == .running, task.taskSurface?.runtime != nil,
                   model.projectActivities[task.id] == nil, task.terminalLabel == nil,
                   model.pendingCardTrash[task.id] == nil {
                    Capsule().fill(CalmVisualStyle.tint(model.accent,scheme:scheme))
                        .frame(width:3,height:13).padding(.leading,2)
                        .accessibilityLabel(model.userText("运行中", "Running")).allowsHitTesting(false)
                }
            }
            .background { ProjectSurface(model:model,id:task.id,capsule:true) }
            .background { TaskDragSourceMarker(id: task.id) { model.reorderCapsule(task.id, dropPoint: $0) } }
            .opacity(model.draggingTaskID == task.id ? 0 : 1)
            .onHover { hovering = $0 }
            .animation(CalmMotion.response(reduced: model.motionReduced), value: hovering)
            .contextMenu {
                if model.pendingCardTrash[task.id] == nil {
                    CardCommands(model: model, id: task.id)
                }
            }
    }
}

struct CalmStrip: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let layout = model.settings.compactLayout == .vertical
            ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 6))
        layout {
            compactToolbar
            tasks
        }
        .frame(width: model.fullCompactSize.width, height: model.fullCompactSize.height)
        .coordinateSpace(name: "compactStrip")
        .id(model.settings.compactLayout)
        .onPreferenceChange(StripSourceBounds.Frames.self) { model.compactSourceFrames = $0 }
        .animation(CalmMotion.layout(reduced: model.motionReduced), value: model.ambientTasks.map(\.id))
        .background { WindowDragArea() }
        .contextMenu {
            Button("Settings…") { model.onSettings?() }
            Button("Hide strip") { model.hide() }
        }
    }
    private var tasks: some View {
        ForEach(model.ambientTasks) { task in
            CalmTaskControl(model: model, task: task).modifier(StripSourceBounds(task: task.id))
                .transition(model.pendingCardTrash[task.id] == nil ? .opacity : .opacity.combined(with: .scale(scale: 0.86)))
        }
    }

    private var compactToolbar: some View {
        toolbar.frame(width: model.settings.compactLayout == .vertical ? 120 : 84, height: 28)
            .modifier(StripSourceBounds(task: nil, visible: !model.stackDimmed))
            .opacity(model.stackDimmed ? 0 : 1)
            .animation(CalmMotion.animation(reduced: model.motionReduced), value: model.stackDimmed)
            .allowsHitTesting(!model.stackDimmed)
            .accessibilityHidden(model.stackDimmed)
    }

    var toolbar: some View {
        ZStack {
            Text(model.settings.compactLayout == .vertical ? "Ferrila" : "")
                .font(.system(size: 9, weight: .semibold, design: .rounded)).tracking(0.5)
                .foregroundStyle(CalmVisualStyle.tint(model.accent, scheme: scheme).opacity(0.8))
                .overlay { WindowDragArea() }
                .opacity(model.showsRequestProgress ? 0 : 1)
                .accessibilityHidden(model.showsRequestProgress)
                .animation(model.motionReduced ? nil : .easeInOut(duration: 0.16), value: model.showsRequestProgress)
            HStack {
                Button {
                    model.taskShelfVisible.toggle()
                } label: {
                    Image(systemName: "square.stack.3d.up").font(.system(size: 11, weight: .medium)).frame(
                        width: 28, height: 26
                    )
                    .overlay(alignment: .topLeading) {
                        if model.hasUnreadReply {
                            Circle().fill(CalmVisualStyle.tint(model.accent, scheme: scheme))
                                .frame(width: 4, height: 4).padding(2)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if model.overflowTaskCount > 0 {
                            Text(model.overflowTaskCount > 9 ? "9+" : "\(model.overflowTaskCount)")
                                .font(.system(size: 7, weight: .semibold, design: .rounded)).monospacedDigit()
                                .padding(.horizontal, 2).frame(minWidth: 10).frame(height: 10)
                                .background(
                                    scheme == .dark
                                        ? Color(red: 0.23, green: 0.22, blue: 0.29)
                                        : Color(red: 0.88, green: 0.87, blue: 0.94), in: Capsule())
                        }
                    }
                }.buttonStyle(WindowDragButtonStyle()).help(model.userText("任务", "Tasks"))
                    .accessibilityLabel(model.userText("任务", "Tasks")).accessibilityIdentifier("capsule-tasks")
                Spacer(minLength: 4)
                Button {
                    model.openNewTask()
                } label: {
                    Image(systemName: "plus").font(.system(size: 11, weight: .medium)).frame(width: 28, height: 26)
                        .background(model.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(WindowDragButtonStyle()).help(model.userText("新建任务","New task"))
                    .accessibilityLabel(model.userText("新建任务","New task")).accessibilityIdentifier("capsule-new-task")
                    .disabled(model.commandThinking)
            }.foregroundStyle(CalmVisualStyle.tint(model.accent, scheme: scheme))
            if !model.compactRailTucked { RequestProgress(model: model) }
        }
    }
}

struct PinnedTasksButton: View {
    @ObservedObject var model: AppModel
    var body: some View {
        HStack(spacing: 3) {
            RequestProgress(model: model)
            Button {
                model.taskShelfVisible.toggle()
            } label: {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 11, weight: .medium)).frame(width: 24, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WindowDragButtonStyle()).foregroundStyle(.secondary)
            .help(model.userText("任务", "Tasks"))
            .accessibilityLabel(model.userText("任务", "Tasks"))
        }
    }
}

extension AppModel {
    func compactSourceFrame(for task: SideTask?) -> CGRect? {
        let anchor = task?.kind == .timer ? timerTool?.id : task?.id
        return compactSourceFrames[anchor] ?? compactSourceFrames[nil]
    }

    func compactAttention(for task: SideTask) -> CapsuleAttention? {
        guard task.kind == .timer else { return capsuleAttention[task.id] }
        return sideTasks.lazy.filter { $0.kind == .timer }
            .compactMap { self.capsuleAttention[$0.id] }.max { $0.started < $1.started }
    }

    var quickMediaTasks: [SideTask] {
        sideTasks.filter { task in
            task.kind == .web && task.isMediaTask && (browserSessions.page(task.id) != nil || task.id == dormantLaunchSession?.taskID)
        }
    }
    var automaticTaskOrder: [SideTask] {
        let media = quickMediaTasks.filter { !$0.hidden }
        let playing = media.first { $0.id == playbackCoordinator.owner && $0.playing } ?? media.first(where: \.playing)
        let timers = visibleTasks.filter { $0.kind == .timer }
        var result = [SideTask]()
        func append(_ task: SideTask?) {
            if let task, work.view(task.id)?.closed != true, !result.contains(where: { $0.id == task.id }) { result.append(task) }
        }
        if let requested = visibleTasks.first(where: { $0.id == ambientRequestID }) {
            if requested.isMediaTask && !requested.playing && taskActivity(requested) == nil {
                append(playing ?? requested)
            } else {
                append(requested)
            }
        }
        if !result.contains(where: { $0.isMediaTask }) {
            append(playing ?? media.first(where: { $0.id == preferredMediaTaskID }) ?? media.first)
        }
        append(timers.first)
        for task in media + timers + listedTasks { append(task) }
        return result
    }
    private var orderedEntries: [SideTask] {
        let fallback = automaticTaskOrder
        let explicit = !taskOrder.isEmpty
        let order = explicit ? taskOrder : learnedTaskOrder
        guard !order.isEmpty else { return fallback }
        let lookup = Dictionary(uniqueKeysWithValues: listedTasks.map { ($0.id, $0) })
        var seen = Set<UUID>()
        var result = order.compactMap { id -> SideTask? in
            guard seen.insert(id).inserted else { return nil }
            return lookup[id]
        }
        for task in explicit ? listedTasks : fallback where seen.insert(task.id).inserted { result.append(task) }
        if !explicit {
            let urgent = fallback.filter {
                ($0.id == ambientRequestID && (!$0.isMediaTask || $0.id == fallback.first?.id))
                    || ($0.isMediaTask && $0.playing && !$0.hidden)
                    || $0.timerNeedsAttention
            }
            let urgentIDs = Set(urgent.map(\.id))
            result = urgent + result.filter { !urgentIDs.contains($0.id) }
        }
        return result
    }
    var quickTasks: [SideTask] {
        var tool = timerTool
        return orderedEntries.compactMap { task in
            guard !task.hidden, timerWindowOwners[task.id] == nil else { return nil }
            guard task.kind == .timer, !detachedIDs.contains(task.id) else { return task }
            defer { tool = nil }
            return tool
        }
    }

    func moveQuickTask(_ id: UUID, to target: UUID) {
        var rows = quickTasks.map(\.id)
        guard let from = rows.firstIndex(of: id), let to = rows.firstIndex(of: target), from != to else { return }
        rows.remove(at: from)
        rows.insert(id, at: to)
        taskRanking.record(id, to < from ? .promote : .demote)
        let grouped = Dictionary(grouping: orderedEntries) { task in
            windowOwner(for: task.id) ?? (task.kind == .timer ? timerTool?.id : nil) ?? task.id
        }
        taskOrder = rows.flatMap { grouped[$0]?.map(\.id) ?? [] }
        persistTaskOrder()
        taskRanking.schedule()
        onResize?(windowSize)
    }

    var orderedTasks: [SideTask] {
        var tool = timerTool
        return orderedEntries.compactMap { task in
            guard windowOwner(for: task.id) == nil else { return nil }
            guard task.kind == .timer else { return task }
            defer { tool = nil }
            return tool
        }
    }
    var ambientTasks: [SideTask] {
        let pending = Set(commandRuns.compactMap { run -> UUID? in
            guard let request = run.context, request.submittedTaskID == nil, request.messageID != nil,
                  let id = request.owner?.id ?? request.placeholderID, !request.previousTasks.contains(id) else { return nil }
            return id
        })
        let limit = min(6, max(1, settings.compactTaskLimit))
        var rows = Array(orderedTasks.filter { !$0.hidden && !pending.contains($0.id) && !readingRequests.awaitingContent.contains($0.id) }
            .prefix(limit))
        // Reserve a destination even for detached cards or cards opened from overflow.
        // Keep window ownership intact so Undo can restore the original document.
        for (id, countdown) in pendingCardTrash.sorted(by: { $0.value.requested < $1.value.requested }) {
            guard countdown.presentation != .row, !rows.contains(where: { $0.id == id }),
                  let task = listedTasks.first(where: { $0.id == id && !$0.hidden }) else { continue }
            if rows.count >= limit, let slot = rows.lastIndex(where: { pendingCardTrash[$0.id] == nil }) {
                rows[slot] = task
            } else {
                rows.append(task)
            }
        }
        return rows
    }
    func reorderCapsule(_ id: UUID, dropPoint: CGPoint) -> Bool {
        let tasks = orderedTasks
        let slots = tasks.indices.compactMap { index in
            compactSourceFrames[tasks[index].id].map { (index: index, frame: $0) }
        }
        guard let source = slots.first(where: { tasks[$0.index].id == id }),
              let first = slots.first, let last = slots.last else { return false }
        let point = CGPoint(x: source.frame.minX + dropPoint.x, y: source.frame.minY + dropPoint.y)
        guard first.frame.union(last.frame).contains(point) else { return false }
        let target: (index: Int, frame: CGRect)?
        if settings.compactLayout == .vertical {
            target = point.y >= source.frame.midY
                ? slots.last { $0.frame.minY <= point.y } : slots.first { $0.frame.maxY >= point.y }
        } else {
            target = point.x >= source.frame.midX
                ? slots.last { $0.frame.minX <= point.x } : slots.first { $0.frame.maxX >= point.x }
        }
        guard let target, target.index != source.index else { return false }
        moveTask(id, by: target.index - source.index)
        return true
    }
    func moveTask(_ id: UUID, before target: UUID?) {
        guard id != target, sideTasks.contains(where: { $0.id == id }),
            target == nil || sideTasks.contains(where: { $0.id == target })
        else { return }
        let original = orderedTasks.map(\.id)
        var ids = original.filter { $0 != id }
        let index = target.flatMap { ids.firstIndex(of: $0) } ?? ids.endIndex
        ids.insert(id, at: index)
        if let old = original.firstIndex(of: id), old != index {
            taskRanking.record(id, index < old ? .promote : .demote)
        }
        for (slot, task) in orderedEntries.enumerated() where windowOwner(for: task.id) != nil {
            ids.insert(task.id, at: min(slot, ids.count))
        }
        taskOrder = ids
        taskRanking.schedule()
        persistTaskOrder()
        onResize?(windowSize)
    }
    func moveTask(_ id: UUID, by offset: Int) {
        let ids = orderedTasks.map(\.id)
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
        let remaining = ids.filter { $0 != id }
        let destination = index + offset
        moveTask(id, before: destination < remaining.count ? remaining[destination] : nil)
    }
    func resetTaskOrder() {
        taskOrder = []
        learnedTaskOrder = []
        persistTaskOrder()
        taskRanking.schedule()
        onResize?(windowSize)
    }
    func setCompactTaskLimit(_ value: Int) {
        let limit = min(6, max(1, value))
        guard settings.compactTaskLimit != limit else { return }
        settings.compactTaskLimit = limit
        if !isLiveTest { settings.save() }
        onResize?(windowSize)
    }
    var overflowTaskCount: Int { listedToolCount - ambientTasks.count }
    var microMediaTasks: [SideTask] {
        ambientTasks.filter { task in quickMediaTasks.contains(where: { $0.id == task.id }) }
    }
    var microTimerTasks: [SideTask] { ambientTasks.filter { $0.kind == .timer } }
    var microWidth: Double { Double(100 + ambientTasks.count * 126) }
    func setCompactLayout(_ layout: CompactLayout) {
        guard settings.compactLayout != layout else { return }
        settings.compactLayout = layout
        if !isLiveTest { settings.save() }
        onResize?(windowSize)
    }
}
