import Combine
import Foundation

extension AppModel {
    @discardableResult func startTimer(seconds: Double, title: String = "Timer", receivedAt: Date = Date(),
                                       keepExpanded: Bool = false, windowID: UUID? = nil) throws -> UUID
    {
        let task = try SideTask.countdown(seconds: seconds, title: title, receivedAt: receivedAt)
        try ToolExecutionScope.current?.bindNewViews?([task.id])
        if let windowID {
            guard detachedIDs.contains(windowID) else { throw PipelineFailure.targetUnavailable }
            timerWindowOwners[task.id] = windowID
            rememberWindows()
        }
        installCountdown(task, fromCommand: RequestRun.current?.submission != nil, keepExpanded: keepExpanded)
        return task.id
    }

    func installCountdown(_ task: SideTask, fromCommand: Bool, keepExpanded: Bool = false) {
        ToolExecutionScope.current?.effectStarted = true
        let presentInShell = !fromCommand && windowOwner(for: task.id) == nil
        let stayOpen = keepExpanded || (!collapsed && !commandPanelVisible && !taskShelfVisible && selectedSideTask?.kind == .timer)
        sideTasks.append(task)
        if let duration = task.duration { predictionEngine.recordTimerDuration(duration) }
        if presentInShell {
            selectedTaskID = task.id
            ambientRequestID = task.id
            collapsed = !stayOpen
            clickExpanded = stayOpen
            webExpanded = false
        }
        commitNativeChanges()
        refreshTaskClock()
        if presentInShell {
            onResize?(windowSize)
            onShow?()
        }
        if let deadline = task.deadline, deadline <= Date() { tickTasks() }
    }
    func openTimerTool() {
        if let tool = timerTool {
            selectTask(tool.id, expanded: true)
            return
        }
        var launcher = SideTask(kind: .timer, title: "Timer")
        launcher.timerToolLauncher = true
        launcher.finished = true
        launcher.status = "Ready"
        sideTasks.append(launcher)
        commitNativeChanges()
        selectTask(launcher.id, expanded: true)
    }
    @discardableResult
    func startTimerFromTool(seconds: Double, title: String, windowID: UUID? = nil) throws -> UUID {
        try startTimer(seconds: seconds, title: title, keepExpanded: true, windowID: windowID)
    }
    func acknowledgeTimerFromTool(_ id: UUID) {
        guard let event = sideTasks.first(where: { $0.id == id })?.pendingTimerReminderID else { return }
        dismissReminder(event)
    }
    func timerOwnerIndex(_ id: UUID) -> Int? {
        guard sideTasks.contains(where: { $0.id == id && $0.kind == .timer }) else { return nil }
        let ownerID: UUID
        if let view = work.view(id) {
            guard view.layout == .single, let native = work.artifact(view.selected)?.native,
                  native.kind == .timer, native.id == id || view.closed != true else { return nil }
            ownerID = native.id
        } else {
            ownerID = id
        }
        guard let i = sideTasks.firstIndex(where: { $0.id == ownerID && $0.kind == .timer && $0.timerToolLauncher != true }),
            ownsTaskClock(sideTasks[i]) else { return nil }
        return i
    }
    @discardableResult
    func timerAction(_ id: UUID, action: String, at now: Date = Date()) -> Bool {
        guard let command = TimerCommand(rawValue: action), let i = timerOwnerIndex(id) else { return false }
        var task = sideTasks[i]
        guard task.applyTimerCommand(command, at: now) else { return false }
        ToolExecutionScope.current?.effectStarted = true
        sideTasks[i] = task
        clearPendingTimerAlarm(for: task.id)
        commitNativeChanges()
        refreshTaskClock()
        reconcileTasks()
        return true
    }
    private func ownsTaskClock(_ task: SideTask) -> Bool {
        guard let view = work.view(task.id), let native = work.artifact(view.selected)?.native else { return true }
        return native.id == task.id
    }

    func refreshTaskClock(at now: Date = Date()) {
        var next: Date?
        for task in sideTasks {
            guard task.deadline != nil || (task.expires != nil && !task.hidden), ownsTaskClock(task) else { continue }
            if let deadline = task.deadline, task.kind == .timer {
                let seconds = ceil(deadline.timeIntervalSince(now))
                let boundary = deadline.addingTimeInterval(-max(0, seconds - 1))
                next = min(next ?? .distantFuture, boundary)
            }
            if let expiry = task.expires, !task.hidden {
                next = min(next ?? .distantFuture, expiry, now.addingTimeInterval(1))
            }
        }
        taskClock?.invalidate()
        guard let next else {
            taskClock = nil
            lastTaskClockTick = nil
            return
        }
        if lastTaskClockTick == nil { lastTaskClockTick = now }
        let clock = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickTasks() }
        }
        taskClock = clock
        RunLoop.main.add(clock, forMode: .common)
    }
    func tickTasks() {
        let now = Date()
        let elapsed = max(0, now.timeIntervalSince(lastTaskClockTick ?? now))
        lastTaskClockTick = now
        var changed = false
        var expired = [UUID]()
        for i in sideTasks.indices {
            guard ownsTaskClock(sideTasks[i]) else { continue }
            if sideTasks[i].terminalLabel != nil, !sideTasks[i].hidden, pointerInside || menuTracking,
                let expiry = sideTasks[i].expires
            {
                sideTasks[i].expires = expiry.addingTimeInterval(elapsed)
            }
            if let deadline = sideTasks[i].deadline, deadline <= now, sideTasks[i].finishCountdownIfDue(at: now) {
                deliverCountdownAlarm(at: i)
                changed = true
            }
            if let end = sideTasks[i].expires, end <= now, !sideTasks[i].hidden {
                if pointerInside || menuTracking {
                    sideTasks[i].expires = now.addingTimeInterval(1)
                    continue
                }
                expired.append(sideTasks[i].id)
            }
        }
        for view in work.snapshot.views.values where view.layout == .together && view.closed != true
            && view.artifacts.contains(where: { work.artifact($0)?.native?.deadline != nil }) {
            try? projectWorkView(view.id)
        }
        if !cardReminderValues.isEmpty { observeCardReminders() }
        objectWillChange.send()
        if changed {
            commitNativeChanges()
            reconcileTasks()
        }
        for id in expired {
            closeTask(id)
            if let index = sideTasks.firstIndex(where: { $0.id == id && $0.expires != nil }) {
                sideTasks[index].expires = nil
            }
        }
        refreshTaskClock(at: now)
    }

    private func deliverCountdownAlarm(at index: Int) {
        let task = sideTasks[index]
        guard timerAlarmView(for: task.id) != nil else { return }
        if !task.hidden {
            ambientRequestID = task.id
            if selectedTaskID == nil { selectedTaskID = task.id }
        }
        let event = appendMessage(task.timerAlarmText, isUser: false, taskID: task.id)
        sideTasks[index].pendingTimerReminderID = event
        presentTimerAlarm(for: task, eventID: event)
    }
}
