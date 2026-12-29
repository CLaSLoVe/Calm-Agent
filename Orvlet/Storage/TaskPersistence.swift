import Foundation

struct SavedTaskList {
    private var unreadable: [Any] = []

    mutating func read(_ data: Data) -> [SideTask] {
        unreadable = []
        let decoder = JSONDecoder()
        var seen: Set<UUID> = []
        if let tasks = try? decoder.decode([SideTask].self, from: data) {
            return tasks.filter { seen.insert($0.id).inserted }
        }
        guard let records = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            unreadable = [data.base64EncodedString()]
            return []
        }
        return records.compactMap { record in
            guard let bytes = try? JSONSerialization.data(withJSONObject: record, options: .fragmentsAllowed),
                let task = try? decoder.decode(SideTask.self, from: bytes) else {
                unreadable.append(record)
                return nil
            }
            return seen.insert(task.id).inserted ? task : nil
        }
    }

    func encoded(_ tasks: [SideTask]) throws -> Data {
        let data = try JSONEncoder().encode(tasks)
        guard !unreadable.isEmpty else { return data }
        let records = try JSONSerialization.jsonObject(with: data) as! [Any]
        return try JSONSerialization.data(withJSONObject: records + unreadable)
    }

    mutating func remove(_ id: UUID) {
        unreadable.removeAll { record in
            guard let key = (record as? [String: Any])?["id"] as? String else { return false }
            return UUID(uuidString: key) == id
        }
    }
}

extension WorkRepository {
    func ownsProjection(_ task: SideTask) -> Bool {
        guard let view = view(task.id), artifact(view.selected) != nil else { return false }
        return view.artifacts.allSatisfy { artifact($0) != nil }
    }

    func isNativeOwner(_ task: SideTask) -> Bool {
        guard [.timer, .calendar, .web].contains(task.kind) || task.isFileCollection else { return false }
        guard let view = view(task.id), let resource = artifact(view.selected)?.native else { return true }
        return resource.id == task.id
    }
}

extension AppModel {
    func loadSideTasks() {
        taskOrder = (preferences.stringArray(forKey: "taskOrder.v1") ?? []).compactMap(UUID.init(uuidString:))
        if let data = preferences.data(forKey: "sideTasks.v1") {
            sideTasks = shelfArchive.read(data).filter { $0.taskSurface == nil && !work.ownsProjection($0) }
        }
        finishDiscardedFiles()
        var pending = Set((preferences.stringArray(forKey: "pendingTaskDeletion.v1") ?? []).compactMap(UUID.init(uuidString:)))
        if let trash = work.snapshot.trash, !trash.isEmpty {
            let projections = Set(sideTasks.map(\.id) + archivedTaskHistory.map(\.id)
                + messages.compactMap(\.taskID) + sessions.entries.compactMap(\.taskID))
            pending.formUnion(projections.intersection(trash.keys))
        }
        if !pending.isEmpty { finishHistoryDeletion(pending) }
        let previous = sideTasks.filter { $0.hidden && work.view($0.id) == nil }
        for task in previous where archiveTaskHistory(task) {
            sideTasks.removeAll { $0.id == task.id }
        }
        if !previous.isEmpty { persistTaskShelf() }
        work.prepareForLaunch()
        let openResults = Set(work.snapshot.views.values.filter { $0.closed != true }.flatMap(\.artifacts))
        for artifact in work.snapshot.artifacts.values where openResults.contains(artifact.id) {
            guard var task = artifact.native, !sideTasks.contains(where: { $0.id == task.id }) else { continue }
            task.hidden = work.view(task.id)?.hidden ?? true
            sideTasks.append(task)
        }
        let retiredPlayers = consolidateSavedMusicPlayers()
        for i in sideTasks.indices {
            if sideTasks[i].kind == .web {
                sideTasks[i].playing = false
                sideTasks[i].status = "Resume page"
            }
            if [.workspace, .result].contains(sideTasks[i].kind),
                ["Preparing…", "Working…", "Queued", "Calculating…"].contains(sideTasks[i].status) {
                sideTasks[i].status = "Interrupted. Retry"
            }
        }
        for task in sideTasks where work.isNativeOwner(task) &&
            (!work.ownsProjection(task) || (task.kind == .web && !retiredPlayers.isEmpty)) {
            _ = work.syncNative(task, goalID: nil)
        }
        for id in retiredPlayers { work.closeView(id) }
        var recorded = Set(archivedTaskHistory.map(\.id))
        var recovered = [SideTask]()
        for view in work.snapshot.views.values {
            guard view.closed == true else { try? projectWorkView(view.id); continue }
            if view.resourceOnly == true || !recorded.insert(view.id).inserted { continue }
            guard let result = work.artifact(view.selected) else { continue }
            var card = result.native ?? view.context?.materialize(view)
                ?? SideTask(id: view.id, kind: .workspace, title: view.title)
            card.id = view.id
            card.hidden = true
            card.prepareForClose(at: Date())
            recovered.append(card)
        }
        if !recovered.isEmpty {
            archivedTaskHistory += recovered
            persistTaskHistory()
        }
        sideTasks.removeAll { task in
            guard let view = work.view(task.id), view.closed == true else { return false }
            return !work.hasOpenView(for: view.selected)
        }
        work.captureViewContext(sideTasks)
        work.save()
        if work.recoveryNeeded {
            dialogue = .notice(userText("部分工作记录无法读取或保存。已保留原始记录，请用兼容版本恢复。","Some work could not be read or saved. Original records were kept. Reopen with a compatible version to recover them."))
        }
        scheduleDataRefresh()
        let retained = Set(work.snapshot.views.values.flatMap(\.artifacts))
        for artifact in work.snapshot.artifacts.values where artifact.definition.runtime != nil &&
            (openResults.contains(artifact.id) || (retained.contains(artifact.id) && artifact.definition.runtime?.continueWhenClosed == true)) && artifact.runtimeState?.phase != .paused && artifact.runtimeState?.phase != .stopped {
            taskRuntime.attach(artifact.id)
        }
        for task in sideTasks {
            guard let alarm = task.pendingTimerReminderID, timerAlarmView(for: task.id) != nil else { continue }
            presentTimerAlarm(for: task, eventID: alarm, restoring: true)
        }
        restoreMessageReminders()
        reconcileTasks()
        refreshTaskClock()
    }

    func commitTaskChanges() {
        publishNativeResources()
        commitDataChanges()
    }

    func commitDataChanges() {
        work.captureViewContext(sideTasks)
        work.save()
        scheduleDataRefresh()
        persistTaskShelf()
    }

    func commitNativeChanges() {
        publishNativeResources()
        work.captureViewContext(sideTasks)
        work.save()
        persistTaskShelf()
    }

    private func publishNativeResources() {
        let run = RequestRun.current
        var changed = Set<UUID>()
        for task in sideTasks where work.isNativeOwner(task) {
            let relevant = work.view(task.id) == nil || run?.owns(task.id) == true
            let id = work.syncNative(task, goalID: relevant ? run?.goalID : nil)
            if relevant { run?.retainResult(id) }
            changed.insert(id)
        }
        projectWorkResults(changed)
    }

    private var preparingTaskIDs: Set<UUID> {
        Set(commandRuns.compactMap { $0.context?.placeholderID } + [requestCardID].compactMap { $0 })
    }

    func persistTaskOrder() {
        guard persistHistory, !isLiveTest else { return }
        let saved = Set(sideTasks.map(\.id)).subtracting(preparingTaskIDs)
        preferences.set(taskOrder.filter(saved.contains).map(\.uuidString), forKey: "taskOrder.v1")
    }

    func persistTaskShelf() {
        guard persistHistory, !isLiveTest else { return }
        persistTaskOrder()
        let preparing = preparingTaskIDs
        let records = sideTasks.filter { !preparing.contains($0.id) && !work.ownsProjection($0) }
        if let data = try? shelfArchive.encoded(records) {
            preferences.set(data, forKey: "sideTasks.v1")
        }
    }
}
