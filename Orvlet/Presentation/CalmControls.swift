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
                model.toggleCapsuleMedia(task)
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

struct CapsuleActionButton: View {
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

struct TaskTrashControl: View {
    let model: AppModel
    let task: SideTask
    let request: CardTrashRequest
    var location = "capsule"
    @Environment(\.colorScheme) private var scheme

    private func cancel() {
        model.undoCardTrash(task.id, countdown: request)
    }

    private var cancelID: String { location + "-trash-undo-" + task.id.uuidString }

    var body: some View {
        switch request.phase {
        case .arriving, .undo: undo
        case .confirm(let interrupts, _): confirmation(interrupts: interrupts)
        case .moving:
            Label(model.userText("移入中…", "Moving…"), systemImage: "trash")
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func confirmation(interrupts: Bool) -> some View {
        let question = interrupts ? model.userText("停止并移入？", "Stop & trash?") : model.userText("移入回收站？", "Trash card?")
        let action = interrupts ? model.userText("停止并移入回收站", "Stop and Move to Trash") : model.deleteTaskLabel
        let cancelButton = Button(action: cancel) {
            Image(systemName: "xmark").foregroundStyle(.secondary).frame(width: 26, height: 28)
        }
        .accessibilityIdentifier(cancelID)
        .accessibilityLabel(model.userText("取消", "Cancel") + " " + request.title)
        .help(model.userText("取消", "Cancel"))
        let confirmButton = Button(role: .destructive) {
            model.confirmCardTrash(task.id, request: request)
        } label: {
            Image(systemName: "trash").foregroundStyle(.red).frame(width: 26, height: 28)
        }
        .accessibilityIdentifier(location + "-trash-confirm-" + task.id.uuidString)
        .accessibilityLabel(action + " " + request.title)
        .help(action + " · " + request.title)
        let subject = VStack(spacing: 1) {
            Text(verbatim: request.title)
                .font(.system(size: 9.5, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
            Text(question).font(.system(size: 10, weight: .semibold, design: .rounded)).minimumScaleFactor(0.9)
        }
        .lineLimit(1).frame(maxWidth: .infinity)
        .help(request.title + "\n" + action)
        // Bottom-edge tabs can be narrower and taller than a side capsule.
        return GeometryReader { area in
            if area.size.width < 112 && area.size.height >= 56 {
                VStack(spacing: 1) {
                    subject
                    HStack(spacing: 12) { cancelButton; confirmButton }
                }
                .padding(.horizontal, 3)
                .frame(maxHeight: .infinity)
            } else {
                HStack(spacing: 0) { cancelButton; subject; confirmButton }
                    .frame(maxHeight: .infinity)
            }
        }
        .font(.system(size: 12, weight: .medium)).buttonStyle(CalmButtonStyle())
    }

    private var undo: some View {
        let tint = CalmVisualStyle.tint(model.accent, scheme: scheme)
        return Button(action: cancel) {
            HStack(spacing: 7) {
                if let deadline = request.deadline {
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
                    Text(verbatim: request.title).lineLimit(1).font(.system(size: 9.5, weight: .medium, design: .rounded))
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
        }
        .buttonStyle(CalmButtonStyle())
        .accessibilityIdentifier(cancelID)
        .accessibilityLabel(model.userText("撤销移入回收站", "Undo Move to Trash") + " " + request.title)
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
                TaskTrashControl(model: model, task: task, request: countdown)
                    .frame(width: CalmVisualStyle.rowWidth, height: CalmVisualStyle.rowHeight)
            } else if task.kind == .timer {
                CalmTimerControl(model: model, task: task)
            } else if let label = task.terminalLabel {
                HStack(spacing: 4) {
                    Button {
                        model.openTaskConversation(task.id)
                    } label: {
                        HStack(spacing: 6) {
                            TaskActivityGlyph(model: model, task: task)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(task.title).font(.system(size: 10, weight: .medium)).lineLimit(1)
                                Text(task.status).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1)
                            }.frame(width: 52, alignment: .leading)
                        }.frame(width: 78, height: 28)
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
                    HStack(spacing: 6) {
                        TaskActivityGlyph(model: model, task: task)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(model.libraryMetadata[task.id]?.name ?? task.title)
                                .font(.system(size: 11, weight: .medium)).truncationMode(.middle)
                            let status = task.attachmentCollection == true ? model.attachmentCountLabel(task.id) : task.status
                            if !status.isEmpty { Text(status).font(.system(size: 9)).foregroundStyle(.secondary) }
                        }.lineLimit(1).frame(width: 82, height: 28, alignment: .leading)
                    }.frame(width: 108, height: 28)
                }.buttonStyle(TaskCardButtonStyle(model: model, id: task.id, opensTask: true))
            } else if let activity = model.projectActivities[task.id] {
                ProjectActivityControl(model:model, task:task, signal:activity)
            } else if task.customCompact == true || shortcut != nil {
                let contentWidth = task.isMediaTask ? 78 : shortcut?.textWidth ?? 108
                // Reserve the usual 52 pt for the name before adding a decorative glyph.
                let showGlyph = contentWidth >= 52 + 26 || model.taskActivity(task)?.statusSymbol != nil
                HStack(spacing: 6) {
                    WebRendererContent {
                        HTMLCardView(
                            markup: task.presentation, compact: true, state: task.state,
                            allowedActions: task.allowedActions,
                            appearance: model.settings.appearance, accent: model.settings.theme.hex,
                            reduceMotion: model.motionReduced, compactHasGlyph: showGlyph, action: { _, _ in }
                        )
                    }
                    .frame(width: contentWidth, height: 28)
                    .overlay(alignment: .leading) {
                        if showGlyph {
                            TaskActivityGlyph(model: model, task: task, symbol: task.isMediaTask ? "waveform" : nil)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay {
                        WindowDragArea(
                            onClick: { model.toggleTaskPresentation(task.id) },
                            onDoubleClick: model.capsuleDoubleClick(task.id),
                            delaySingleClick: model.taskClickWillCollapse(task.id),
                            onOutsideDrop: model.outsideDropHandler(for: task.id), taskID: task.id,
                            taskPreview: model.dragAppearance(task.id),
                            dragging: { model.draggingTaskID = $0 ? task.id : nil })
                    }
                    .accessibilityLabel(task.title)
                    if task.isMediaTask {
                        Button {
                            model.toggleCapsuleMedia(task)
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
            } else if task.isMediaTask && !model.externalBrowser {
                CalmMediaControl(model: model, task: task)
            } else if let markup = task.markup ?? task.plan?.markup, !markup.compactHTML.isEmpty {
                WebRendererContent {
                    HTMLCardView(
                        markup: markup, compact: true, state: task.state, allowedActions: task.allowedActions,
                        appearance: model.settings.appearance, accent: model.settings.theme.hex,
                        reduceMotion: model.motionReduced, action: { _, _ in }
                    )
                }
                .frame(width: 108, height: 28)
                .overlay(alignment: .leading) { TaskActivityGlyph(model: model, task: task).allowsHitTesting(false) }
                .overlay {
                    WindowDragArea(
                        onClick: { model.toggleTaskPresentation(task.id) },
                        onDoubleClick: model.capsuleDoubleClick(task.id),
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
                        ? Color.white.opacity(hovering ? 0.13 : 0.065) : Color.white.opacity(hovering ? 1 : 0.91)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10).strokeBorder(
                        scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.95), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(scheme == .dark ? 0.11 : 0.075), radius: 4, y: 2)
                .animation(CalmMotion.response(reduced: model.motionReduced), value: hovering)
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
            .springDestination(model,task:task)
            .background { TaskDragSourceMarker(id: task.id) { model.reorderCapsule(task.id, dropPoint: $0) } }
            .opacity(model.draggingTaskID == task.id ? 0 : 1)
            .onHover { hovering = $0 }
            .contextMenu {
                if model.pendingCardTrash[task.id] == nil {
                    CardCommands(model: model, id: task.id)
                }
            }
    }
}

struct CalmStrip: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let layout = model.floatingStrip
        let tasks = model.ambientTasks
        let handle = model.stackDimmed && tasks.isEmpty ? layout.idle : layout.grip
        ZStack(alignment: .topLeading) {
            CapsuleGrip(model: model)
                .frame(width: handle.width, height: handle.height)
                .offset(x: handle.minX, y: handle.minY)
            ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                let slot = layout.row(index)
                CalmTaskControl(model: model, task: task)
                    .modifier(StripSourceBounds(task: task.id))
                    .offset(x: slot.minX, y: slot.minY)
                    .transition(.opacity)
            }
            toolbar
                .frame(width: layout.toolbar.width, height: layout.toolbar.height)
                .modifier(StripSourceBounds(task: nil, visible: !model.stackDimmed))
                .calmOpacity(model.stackDimmed ? 0 : 1, reduced: model.motionReduced)
                .allowsHitTesting(!model.stackDimmed)
                .accessibilityHidden(model.stackDimmed)
                .offset(x: layout.toolbar.minX, y: layout.toolbar.minY)
        }
        .animation(CalmMotion.layout(reduced: model.motionReduced), value: tasks.map(\.id))
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .coordinateSpace(name: "compactStrip")
        .id(model.settings.compactLayout)
        .onPreferenceChange(StripSourceBounds.Frames.self) { model.compactSourceFrames = $0 }
        .background { WindowDragArea() }
        .contextMenu {
            Button(model.userText("隐藏胶囊", "Hide strip")) { model.hide() }
        }
    }

    var toolbar: some View {
        HStack(spacing: 0) {
            ForEach(CapsuleTool.allCases, id: \.self) { tool in
                if tool != .windows { Spacer(minLength: 0) }
                CapsuleToolbarButton(model: model, tool: tool)
            }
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
            .help(model.userText("活动窗口", "Active Windows"))
            .accessibilityLabel(model.userText("活动窗口", "Active Windows"))
            .accessibilityIdentifier("capsule-tasks")
        }
    }
}

extension AppModel {
    func capsuleDoubleClick(_ id: UUID) -> (() -> Void)? {
        guard libraryHasOriginal(id) else { return nil }
        return { [weak self] in self?.openTaskFromDoubleClick(id) }
    }

    func toggleCapsuleMedia(_ task: SideTask) {
        presentationMemory.used(task, in: .capsule)
        taskRanking.record(task.id, .control)
        controlMedia(task.id, operation: "toggle")
    }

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
    func setCapsuleMode(_ value: CapsuleMode) {
        guard settings.capsuleMode != value else { return }
        settings.capsuleMode = value
        savePreferences()
        refreshHover()
    }
    func setCompactTaskLimit(_ value: Int) {
        let limit = min(6, max(1, value))
        guard settings.compactTaskLimit != limit else { return }
        settings.compactTaskLimit = limit
        savePreferences()
        onResize?(windowSize)
    }
    var overflowTaskCount: Int { listedToolCount - ambientTasks.count }
    var microMediaTasks: [SideTask] {
        ambientTasks.filter { task in quickMediaTasks.contains(where: { $0.id == task.id }) }
    }
    var microTimerTasks: [SideTask] { ambientTasks.filter { $0.kind == .timer } }
    func setCompactLayout(_ layout: CompactLayout) {
        guard settings.compactLayout != layout else { return }
        settings.compactLayout = layout
        savePreferences()
        onResize?(windowSize)
    }
}
