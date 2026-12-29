import Combine
import SwiftUI
import WebKit

extension AppModel {
    // A transcript is not an edit capability. Only an idle, unmaterialized
    // conversation can be replaced by the first result it produces.
    func canMaterializeConversation(_ id: UUID) -> Bool {
        if let row = sideTasks.first(where: { $0.id == id }),
           row.conversationOnly != true || row.codexWorkspaceID != nil { return false }
        return work.view(id) == nil && !archivedTaskHistory.contains { $0.id == id } &&
            attachments(for:id).isEmpty && runOwning(id) == nil
    }

    func beginAmbientRequest(_ text: String, taskID: UUID? = nil, messageID: UUID? = nil) {
        adaptive.blockedSources.remove(taskID ?? browser.id)
        var request = TaskRequestContext(
            input: text, receivedAt: requestReceivedAt, startPolicy: settings.taskStartPolicy)
        request.previousTasks = Set(sideTasks.map(\.id))
        request.submittedTaskID = taskID
        request.sourceCandidateID = taskID ?? (messageID == nil && RequestRun.current?.forceNewTask != true ? selectedSideTask?.id : nil)
        request.messageID = messageID
        if let taskID, let i = sideTasks.firstIndex(where: { $0.id == taskID }) {
            let thread = RequestRun.current?.submission?.conversationDestination?.task ?? taskID
            if thread != taskID { request.replyTaskID = thread }
            associateMessages(requestID:request.id, messageID:messageID, taskID:thread)
            sideTasks[i].terminalLabel = nil
            sideTasks[i].expires = nil
            taskActivityReceipts[taskID] = nil
            request.owner = .init(id: taskID, kind: sideTasks[i].kind)
            activeRequest = request
            ambientRequestID = taskID
            if sideTasks[i].kind == .workspace { sideTasks[i].status = "Working…" }
            sideTasks[i].hidden = false
            onShow?()
            return
        }
        let thread = messageID.flatMap { mid in messages.first(where: { $0.id == mid })?.taskID }
        let existing = sideTasks.first { $0.id == thread }
        let separate = thread.map { !canMaterializeConversation($0) } ?? false
        if separate { request.replyTaskID = thread }
        var task = SideTask(id: separate ? UUID() : thread ?? UUID(), kind: .result,
                            title: String(text.prefix(80)))
        if !separate, let existing {
            task.title = existing.title
            task.created = existing.created
            request.previousTasks.remove(existing.id)
        }
        task.conversationOnly = true
        taskActivityReceipts[task.id] = nil
        task.status = "Preparing…"
        task.intent = text
        request.placeholderID = task.id
        activeRequest = request
        ambientRequestID = task.id
        if let index = sideTasks.firstIndex(where: { $0.id == task.id }) { sideTasks[index] = task }
        else { sideTasks.append(task) }
        associateMessages(requestID: request.id, messageID: messageID, taskID: thread ?? task.id)
        onResize?(windowSize)
        onShow?()
    }
    @discardableResult
    func finishAmbientRequest() -> WorkGoal.Status {
        let completion = currentRun.completion
        if let request = activeRequest {
            Diagnostics.record(
                "request_finished",
                [
                    "requestID": request.id.uuidString, "stage": request.stage.rawValue,
                    "seconds": Date().timeIntervalSince(request.receivedAt), "failed": taskFailed, "status": completion.goal.rawValue,
                    "cancelled": Task.isCancelled,
                ])
        }
        if let owner = activeRequest?.owner, taskActionJobs[owner.id] == nil {
            if let activity = completion.activity, activeRequest?.presentationFailure == nil {
                let edited = activity == .succeeded ? currentRun.verifiedCardEdits.contains(owner.id)
                    : currentRun.isEditingCard(owner.id)
                recordTaskOutcome(owner.id, activity, edit: edited)
            }
            if let i = sideTasks.firstIndex(where: { $0.id == owner.id }) {
                if owner.kind == .workspace && sideTasks[i].status == "Working…" {
                    sideTasks[i].status = completion.goal == .completed ? "Ready"
                        : completion.activity?.label ?? completion.draftStatus
                } else if owner.kind == .result && completion.goal == .stopped {
                    sideTasks[i].status = completion.draftStatus
                }
            }
        }
        if completion.goal == .completed {
            for id in currentRun.verifiedCardEdits where id != activeRequest?.owner?.id && runOwning(id) == nil {
                recordTaskOutcome(id, .succeeded, edit: true)
            }
        }
        if (completion.goal == .completed || completion.goal == .delegated || currentRun.strategyPause), (agent.replyKind == .information || currentRun.strategyPause), let id = activeRequest?.owner?.id ?? requestCardID {
            sideTasks.removeAll { $0.id == id && !$0.isRetainedCard }
            if ambientRequestID == id { ambientRequestID = nil }
        }
        if let id = requestCardID, activeRequest?.replyTaskID != nil {
            sideTasks.removeAll { $0.id == id && $0.conversationOnly == true }
            if ambientRequestID == id { ambientRequestID = nil }
        }
        if let id = requestCardID, let i = sideTasks.firstIndex(where: { $0.id == id }) {
            sideTasks[i].status = completion.draftStatus
            if completion.goal == .completed && sideTasks[i].terminalLabel == nil {
                sideTasks[i].terminalLabel = sideTasks[i].title + ", done"
                sideTasks[i].expires = Date().addingTimeInterval(10)
            }
            if ambientRequestID == id { ambientRequestID = nil }
        }
        if completion.goal == .completed, agent.replyKind == .success, let id = activeRequest?.owner?.id,
            let task = sideTasks.first(where: { $0.id == id }), task.terminalLabel == nil,
            task.kind == .web || task.kind == .workspace
        {
            interfaceMemory.remember(task, purpose: task.intent ?? activeRequest?.input ?? task.title)
        }
        let finished = activeRequest
        refreshTaskClock()
        if completion.goal == .completed, let request = finished, let id = request.owner?.id,
           request.submittedTaskID == nil, !request.previousTasks.contains(id),
           request.presentationFailure == nil, request.messageID != nil, !Task.isCancelled {
            let view = currentRun.initialProjectView(excluding: request.previousTasks) ?? id
            presentNewTask(view, request: request.input, nextUse: agent.requestIntent.placement?.nextUse)
        }
        activeRequest = nil
        commitTaskChanges()
        reconcileTasks()
        return completion.goal
    }
    func failAmbientRequest(_ message: String) {
        guard activeRequest?.presentationFailure == nil else { return }
        let id = activeRequest?.owner?.id ?? requestCardID
        if let i = sideTasks.firstIndex(where: { $0.id == id }) {
            if sideTasks[i].kind == .result {
                sideTasks[i].status = "Task failed"
                sideTasks[i].detail = message
            }
            recordTaskOutcome(sideTasks[i].id, .failed)
            if sideTasks[i].kind == .result, activeRequest?.replyTaskID == nil {
                activeRequest?.owner = .init(id: sideTasks[i].id, kind: .result)
                activeRequest?.placeholderID = nil
            }
        }
    }
    func preparingRun(for task: SideTask) -> RequestRun? {
        let runs = commandRuns.isEmpty ? [currentRun] : commandRuns
        return runs.first { run in
            guard let request = run.context else { return false }
            if request.placeholderID == task.id { return true }
            guard busy else { return false }
            if let owner = request.owner, owner.id == task.id, owner.kind != .web { return true }
            return request.pageID == task.id && !task.isMediaTask
        }
    }
    var listedTasks: [SideTask] { sideTasks.filter { work.view($0.id)?.closed != true } }
    func windowOwner(for id: UUID) -> UUID? {
        detachedIDs.contains(id) ? id : timerWindowOwners[id]
    }
    var visibleTasks: [SideTask] { listedTasks.filter { !$0.hidden && windowOwner(for: $0.id) == nil } }
    var timerEntries: [SideTask] { timerEntries(for: listedTasks) }
    func timerEntries(in windowID: UUID?) -> [SideTask] {
        timerEntries(for: listedTasks.filter { windowOwner(for: $0.id) == windowID })
    }
    private func timerEntries(for views: [SideTask]) -> [SideTask] {
        let ownerIDs = Set(views.filter { $0.kind == .timer }.map { task in
            work.view(task.id).flatMap { work.artifact($0.selected)?.native?.id } ?? task.id
        })
        return sideTasks.filter { ownerIDs.contains($0.id) && $0.kind == .timer && $0.timerToolLauncher != true }
    }
    var attachedTimerEntries: [SideTask] { timerEntries(in: nil) }
    var primaryTimerEntry: SideTask? {
        primaryTimer(in: nil)
    }
    func primaryTimer(in window: UUID?) -> SideTask? {
        let entries = timerEntries(in: window)
        return entries.filter { $0.pendingTimerReminderID != nil }.max { ($0.completedAt ?? $0.created) < ($1.completedAt ?? $1.created) }
            ?? entries.filter { $0.deadline != nil }.min { ($0.deadline ?? .distantFuture) < ($1.deadline ?? .distantFuture) }
            ?? entries.first(where: { !$0.finished })
            ?? entries.max { ($0.completedAt ?? $0.created) < ($1.completedAt ?? $1.created) }
    }
    var timerTool: SideTask? {
        let views = listedTasks.filter { $0.kind == .timer && windowOwner(for: $0.id) == nil }
        guard let anchor = views.first(where: { $0.timerToolLauncher == true }) ?? views.min(by: { a, b in
            a.created == b.created ? a.id.uuidString < b.id.uuidString : a.created < b.created
        }) else { return nil }
        var tool = primaryTimerEntry ?? anchor
        tool.id = anchor.id
        tool.title = "Timer"
        tool.terminalLabel = nil
        tool.hidden = views.allSatisfy(\.hidden)
        return tool
    }
    var listedToolCount: Int {
        let tasks = listedTasks.filter { windowOwner(for: $0.id) == nil }
        let timers = tasks.filter { $0.kind == .timer }.count
        return tasks.count - max(0, timers - 1)
    }
    var selectedSideTask: SideTask? { visibleTasks.first { $0.id == selectedTaskID } ?? visibleTasks.first }
    func reconcileTasks() {
        if !visibleTasks.contains(where: { $0.id == selectedTaskID }) { selectedTaskID = visibleTasks.first?.id }
        if !docked && visibleTasks.isEmpty && !taskShelfVisible && !commandPanelVisible && !hasUnreadReply && !busy
            && feedback == nil
        {
            onHide?()
        }
        onResize?(windowSize)
    }
    func toggleTaskPresentation(_ id: UUID) {
        taskRanking.record(id, .open)
        if taskClickWillCollapse(id) {
            collapse()
        } else {
            selectTask(id, expanded: true)
        }
    }
    func taskClickWillCollapse(_ id: UUID) -> Bool {
        guard !collapsed, !taskShelfVisible, !commandPanelVisible else { return false }
        return selectedTaskID == id || (selectedSideTask?.kind == .timer && timerTool?.id == id)
    }
    func openConversationLink(_ url: URL, owner: UUID) {
        guard (try? PublicDataClient.url(url.absoluteString)) != nil,
              messages.contains(where:{ $0.taskID == owner }) else { return }
        if sideTasks.contains(where:{ $0.id == owner }) { openHandoff(url,taskID:owner); return }
        do {
            let source = try HandoffSource(taskID:owner,destination:url,model:self)
            selectedTaskID = owner
            handoffSource = source
            taskShelfVisible = false
            showPage()
        } catch { lastActionError = error.localizedDescription }
    }

    func openHandoff(_ url: URL, taskID: UUID) {
        if selectedTaskID == taskID, let source = handoffSource, source.taskID == taskID, source.destination == url {
            taskShelfVisible = false
            showPage()
            return
        }
        guard selectTask(taskID, expanded: true, preferSource: false) else { return }
        do {
            handoffSource = try HandoffSource(taskID: taskID, destination: url, model: self)
            webExpanded = true
            onResize?(windowSize)
        } catch {
            deliverReply(userText("无法读取这份原件。", "Could not read this source."), kind: .failure, taskID: taskID)
        }
    }
    func openTaskFromDoubleClick(_ id: UUID) {
        guard let task = sideTasks.first(where: { $0.id == id }) else { return }
        taskRanking.record(id, .open)
        if let citation = task.reading?.references?.first, let url = try? PublicDataClient.url(citation.url) {
            openHandoff(url, taskID: id)
            return
        }
        if let file = task.workFile {
            guard let url = try? file.existingURL() else {
                deliverReply(userText("找不到或无法打开这份文件。", "This file is missing or could not be opened."), kind: .failure, taskID: id)
                return
            }
            openHandoff(url, taskID: id)
            return
        }
        if task.kind == .workspace, task.taskSurface?.apiData?.recordPagePointer != nil,
            let raw = task.liveValues?["recordPageURL"], let url = try? PublicDataClient.url(raw) {
            openHandoff(url, taskID: id)
            return
        }
        if task.kind == .web { stopCommand(for: id); setContentPreference(id, source: true) }
        selectTask(id, expanded: true, preferSource: task.kind == .web)
    }
    @discardableResult
    func selectTask(_ id: UUID, expanded: Bool = false, preferSource: Bool? = nil) -> Bool {
        guard work.view(id)?.closed != true else { return false }
        if expanded, let countdown = pendingCardTrash[id] {
            undoCardTrash(id, countdown: countdown)
            guard pendingCardTrash[id] == nil else { return false }
        }
        if expanded { libraryUsed(id) }
        if let windowID = windowOwner(for: id) {
            if let preferSource { setContentPreference(id, source: preferSource) }
            if expanded && commandPanelVisible { hideCommandPanel(restoreFocus:false) }
            return floatingWindows.focus(windowID, expand:expanded)
        }
        if (runOwning(id) ?? currentRun).context?.placeholderID == id {
            openTaskConversation(id)
            return true
        }
        if handoffSource?.taskID != id || !collapsed { handoffSource = nil }
        upgradeStandardCard(id)
        guard let task = sideTasks.first(where: { $0.id == id }) else { return false }
        let openingSource = expanded && (preferSource ?? task.opensSourceByDefault) && task.kind == .web
        lastActionError = nil
        if task.taskSurface?.apiData != nil, taskActionJobs[id] == nil, task.automaticRefreshPaused != true,
            work.view(id).flatMap({ work.artifact($0.selected) })?.automaticRefreshPaused != true,
            Date().timeIntervalSince(task.dataUpdatedAt ?? .distantPast) >= 60
        {
            refreshAPIData(id)
        }
        if feedback?.kind == .success { dismissFeedback() }
        if task.kind == .web, dormantLaunchSession?.taskID == id || browserSessions.page(id) == nil {
            do { _ = try beginTaskSourceRestore(task) } catch {
                lastActionError = error.localizedDescription
                return false
            }
        }
        if task.hidden, let i = sideTasks.firstIndex(where: { $0.id == id }) {
            work.showView(id)
            sideTasks[i].hidden = false
            sideTasks[i].expires = nil
            commitTaskChanges()
        }
        if commandPanelVisible { hideCommandPanel(restoreFocus: false) }
        taskShelfVisible = false
        selectedTaskID = id
        if expanded { floatingWindows.noteInteraction(nil) }
        if task.kind == .web && !busy {
            activateSelectedSource()
            if !hasCustomSurface { adaptive.changed() }
        }
        webExpanded = openingSource
        collapsed = !expanded
        clickExpanded = expanded
        onResize?(windowSize)
        onShow?()
        refreshHover()
        if expanded && task.reading == nil && task.kind != .web && task.kind != .timer && !task.generated { decorateTask(id) }
        return true
    }

    func showTask(_ id: UUID) {
        _ = restoreHistoryTask(id, showCard: false)
    }
    func closeTaskTool(_ id: UUID) {
        guard sideTasks.first(where: { $0.id == id })?.kind == .timer else {
            closeTask(id)
            return
        }
        let owner = windowOwner(for: id)
        let entries = listedTasks.filter { $0.kind == .timer && windowOwner(for: $0.id) == owner }
        for entry in entries where entry.id != owner { closeTask(entry.id) }
        if let owner { closeTask(owner) }
        refreshTaskClock()
    }
    func mediaStatus(for task: SideTask, observation: [String: Any], sourceAccessIssue: String?) -> String {
        if sourceAccessIssue != nil { return "Access needed" }
        if task.playing { return "Playing" }
        if !task.hasMedia {
            let error = observation["mediaError"] as? String ?? ""
            if !error.isEmpty || musicErrors[task.id] != nil { return "Open page to continue" }
            return "Loading…"
        }
        return "Paused"
    }
    func upsertWebTask(_ plan: SurfacePlan? = nil, activate: Bool = false) {
        guard !webURL.isEmpty else { return }
        let id = browser.id
        guard !sideTasks.contains(where: { $0.id == id && $0.terminalLabel != nil }) else { return }
        let index = sideTasks.firstIndex { $0.id == id }
        var card = index.map { sideTasks[$0] } ?? SideTask(id: id, kind: .web, title: trackTitle)
        if let previous = card.sourceURL, URL(string: previous)?.host != URL(string: webURL)?.host {
            endBackgroundListening(clearTaskIntent: true)
        }
        card.updateMediaRole(primary: browser.lastState["mediaPrimary"] as? Bool, url: webURL)
        if requestPageID == id, activeRequest?.expectsPlayback == true {
            card.listening = true
            if !detachedIDs.contains(id) { card.prefersSource = false }
            if let role = activeRequest?.musicSessionRole {
                card.musicSessionRole = card.musicSessionRole ?? role
            }
        }
        if backgroundListening {
            card.listening = true
        }
        if card.sourceURL != webURL {
            card.plan = nil
            card.liveValues = nil
            card.markup = nil
            card.customCompact = nil
            card.interfaceRecipeID = nil
        }
        if browser.sourceAccessIssue == nil { card.title = trackTitle }
        else if index == nil { card.title = activeRequest?.input ?? "Media source" }
        card.sourceURL = webURL
        if requestPageID == id { card.intent = activeRequest?.input }
        card.hasMedia = hasMedia
        card.playing = isPlaying
        card.muted = browser.lastState["muted"] as? Bool
        card.plan = plan ?? card.plan ?? surface
        card.markup = nil
        card.generated = card.plan?.markup != nil
        if plan?.markup != nil {
            card.interfaceIssue = nil
            resolveTaskIssue(id, source: .interface)
        }
        if let recipeID = card.plan?.interfaceRecipeID {
            card.interfaceRecipeID = recipeID
            card.customCompact = true
        }
        card.status =
            card.isMediaTask
            ? mediaStatus(for: card, observation: browser.lastState, sourceAccessIssue: browser.sourceAccessIssue) : (URL(string: webURL)?.host ?? "Ready")
        if activate { card.hidden = false }
        if let index { sideTasks[index] = card } else { sideTasks.append(card) }
        if selectedTaskID == nil || (activate && !backgroundRequest) { selectedTaskID = id }
        commitTaskChanges()
        onResize?(windowSize)
        if activate { onShow?() }
    }
    func interfaceIntent(for id: UUID) -> String {
        let task = sideTasks.first { $0.id == id }
        return task?.intent
            ?? (task?.listening == true
                ? "Listening to this page's media" : "Show useful live information and controls for this webpage")
    }
    func updateBackgroundTask(_ id: UUID, data: [String: Any]) {
        guard let i = sideTasks.firstIndex(where: { $0.id == id }), sideTasks[i].terminalLabel == nil else { return }
        sideTasks[i].updateMediaRole(primary: data["mediaPrimary"] as? Bool, url: data["url"] as? String)
        if let title = data["title"] as? String, browserSessions.parked[id]?.sourceAccessIssue == nil { sideTasks[i].title = title }
        if let url = data["url"] as? String {
            if sideTasks[i].sourceURL != url {
                sideTasks[i].plan = nil
                sideTasks[i].generated = false
                sideTasks[i].liveValues = nil
                sideTasks[i].markup = nil
                sideTasks[i].customCompact = nil
                sideTasks[i].interfaceRecipeID = nil
            }
            sideTasks[i].sourceURL = url
            if sideTasks[i].plan == nil, let plan = browserSessions.parked[id]?.reusableMediaSurface(data) {
                sideTasks[i].plan = plan
                sideTasks[i].generated = plan.markup != nil
            }
        }
        if let media = data["hasMedia"] as? Bool { sideTasks[i].hasMedia = media }
        if let muted = data["muted"] as? Bool { sideTasks[i].muted = muted }
        updateLiveReadings(id, data: data)
        receiveMusicState(id, data: data)
        if let playing = data["playing"] as? Bool {
            sideTasks[i].playing = playing
            if sideTasks[i].isMediaTask {
                sideTasks[i].status = mediaStatus(for: sideTasks[i], observation: data, sourceAccessIssue: browserSessions.parked[id]?.sourceAccessIssue)
            }
        }
    }
    static let missingPageReadingsIssue = "The source is unavailable. Open the page to reconnect."

    func updateLiveReadings(_ id: UUID, data: [String: Any]) {
        guard let i = sideTasks.firstIndex(where: { $0.id == id }), sideTasks[i].terminalLabel == nil,
            let url = data["url"] as? String, url == sideTasks[i].sourceURL
        else { return }
        guard let readings = sideTasks[i].plan?.readings, !readings.isEmpty else {
            if sideTasks[i].dataIssue == Self.missingPageReadingsIssue {
                sideTasks[i].dataIssue = nil
                resolveTaskIssue(id, source: .readings)
            }
            return
        }
        guard let values = data["readings"] as? [String: String] else { return }
        let bound = Dictionary(readings.map { ($0.key, values[$0.key] ?? "—") }, uniquingKeysWith: { first, _ in first })
        let missing = bound.values.contains { $0 == "—" || $0.isEmpty }
        if missing, sideTasks[i].dataIssue == nil || sideTasks[i].dataIssue == Self.missingPageReadingsIssue {
            sideTasks[i].dataIssue = Self.missingPageReadingsIssue
            let unavailable = readings.filter { bound[$0.key] == "—" || bound[$0.key]?.isEmpty == true }.map(\.key)
            reportTaskIssue(id, source: .readings,
                detail: "The page no longer provides these readings: " + unavailable.joined(separator: ", ") + ". Reopen the source or update this view.")
        } else if !missing, sideTasks[i].dataIssue == Self.missingPageReadingsIssue {
            sideTasks[i].dataIssue = nil
            resolveTaskIssue(id, source: .readings)
        }
        if !missing { sideTasks[i].dataUpdatedAt = Date() }
        if sideTasks[i].liveValues != bound { sideTasks[i].liveValues = bound }
    }
    func closeTask(_ id: UUID) {
        guard let task = sideTasks.first(where: { $0.id == id }), work.view(id)?.closed != true else { return }
        rememberLibraryCard(id)
        let view = work.view(id)
        let previous = archivedTaskHistory
        guard archiveTaskHistory(task) else {
            lastActionError = userText("无法保存，卡片仍保持打开。", "Could not save. The card is still open.")
            return
        }
        do {
            try work.closeProject(id, context: task)
        } catch {
            archivedTaskHistory = previous
            persistTaskHistory()
            lastActionError = error.localizedDescription
            return
        }
        removePresentation(id)
        if handoffSource?.taskID == id { handoffSource = nil }
        if selectedTaskID == id && !taskShelfVisible { collapse() }
        stopTaskActions(id)
        pendingRoutingRequests.removeAll { $0.taskID == id }
        if routingRequest?.taskID == id { globalRoutingTask?.cancel(); routingRequest = nil }
        stopCommand(for: id)
        if id == requestCardID {
            activeRequest?.placeholderID = nil
            if ambientRequestID == id { ambientRequestID = nil }
        }
        let alarm = timerAlarmView(for: id) == nil ? nil : task.pendingTimerReminderID
        if alarm == nil { clearPendingTimerAlarm(for: id) }
        removeReminders { $0.owner == id && $0.id != alarm }
        adaptive.blockedSources.remove(id)
        if let view {
            cancelWorkflow(in: view)
            try? projectWorkView(id)
            if task.kind == .web, work.artifact(view.selected)?.native?.id != id,
               browserSessions.page(id) != nil {
                closeWebTask(id)
            }
            for result in view.artifacts where !work.hasOpenView(for: result) {
                releaseClosedResult(result)
            }
        } else if task.kind == .web {
            closeWebTask(id)
        } else {
            sideTasks.removeAll { $0.id == id }
        }
        refreshTaskClock()
        commitTaskChanges()
        reconcileTasks()
    }

    func releaseClosedResult(_ result: UUID) {
        let item = work.artifact(result)
        if item?.definition.runtime?.continueWhenClosed != true ||
            item?.runtimeState?.phase == .paused || item?.runtimeState?.phase == .stopped {
            taskRuntime.detach(result)
        }
        workJobTokens[result] = nil
        workJobs.removeValue(forKey: result)?.cancel()
        journalQueue.removeValue(forKey: result)?.job.cancel()
        dataRefreshAttempts[result] = nil
        guard let resource = work.artifact(result)?.native else { return }
        let owner = resource.id
        clearPendingTimerAlarm(for: owner)
        if resource.kind == .web {
            if browserSessions.page(owner) === browser { saveSession(force: true) }
            closeWebTask(owner)
        } else {
            stopTaskActions(owner)
            sideTasks.removeAll { $0.id == owner }
        }
    }
    func controlMedia(_ id: UUID, operation: String, trace: RequestTrace? = nil) {
        if !(externalBrowser && id == browser.id),
            let task = sideTasks.first(where: { $0.id == id }), task.isMediaTask,
            MusicTrack.sourceID(task.sourceURL ?? "") != nil || browserSessions.page(id) == nil
        {
            musicControl(id, operation: operation, trace: trace)
            return
        }
        guard ["play", "pause", "toggle", "next"].contains(operation),
            let task = sideTasks.first(where: { $0.id == id }), task.isMediaTask
        else { return }
        let operation = operation == "toggle" ? (task.playing ? "pause" : "play") : operation
        recordTaskEvent(id, operation + " requested")
        let detail = settings.commandBarLanguage.text("正在控制播放", "Updating playback")
        let finish = trace?.beginStage()
        if dormantLaunchSession?.taskID == id {
            directAction(task.title, detail: detail) { [self] in
                defer { finish?() }
                do {
                    try Task.checkCancellation()
                    try await wakeDormantSource(id)
                    try Task.checkCancellation()
                    controlMedia(id, operation: operation, trace: trace)
                } catch is CancellationError {} catch {
                    reportTaskIssue(id, source: .playback, detail: error.localizedDescription)
                }
            }
            return
        }
        let controller = browserSessions.page(id)
        if operation == "pause" {
            if busy && requestPageID == id { cancel() }
        }
        if (operation == "pause" || operation == "play") && id == browser.id { cancelRestoration() }
        if operation == "pause" || operation == "play" { controller?.setUserPlaybackPaused(operation == "pause") }
        let generation = controller?.playbackGeneration
        let navigation = controller?.navigationGeneration
        directAction(task.title, detail: detail) { [self] in
            defer { finish?() }
            @MainActor func current() -> Bool {
                !Task.isCancelled && generation == controller?.playbackGeneration && navigation == controller?.navigationGeneration
                    && controller?.disposed != true && sideTasks.contains { $0.id == id }
            }
            await controller?.applyPlaybackPolicy()
            guard current() else { return }
            do {
                let result: [String: Any]
                if externalBrowser && id == browser.id {
                    result = try await performBrowserAction(["action": "media", "operation": operation])
                } else if let controller {
                    result = try await controller.action(["action": "media", "operation": operation])
                } else { return }
                guard current(), ["play", "pause"].contains(operation) else { return }
                if operation == "play", let controller {
                    _ = try await verifyPlaybackProgress(controller, from: result)
                } else if result["hasMedia"] as? Bool != true || result["playing"] as? Bool != false {
                    throw AppError.message(userText("播放器未确认暂停。", "The player did not confirm pause."))
                }
                guard current() else { return }
                confirmMusicControl(id, operation: operation, controller: controller)
                trace?.ready(cards: [id])
                recordTaskEvent(id, operation + " verified")
            } catch is CancellationError {
            } catch {
                guard current(), let i = sideTasks.firstIndex(where: { $0.id == id }) else { return }
                sideTasks[i].status = "Open page to continue"
                reportMusicControlError(id, operation: operation, detail: error.localizedDescription)
                recordTaskEvent(id, operation + " failed")
            }
        }
    }
    func cardAction(_ id: UUID, action: String, value: String?, fromCapsule: Bool = false) {
        if !["expand","dismiss","source","calendar"].contains(action), let view = work.view(id),
            view.layout != .together, let native = work.artifact(view.selected)?.native, native.id != id {
            if view.layout == .select && (action == "selectWorkResult" || native.mediaActions[action] != nil) {
                performTaskAction(id, action: action, value: value)
            } else {
                cardAction(native.id, action: action, value: value, fromCapsule: fromCapsule)
            }
            return
        }
        taskRanking.record(id, .control)
        guard let task = sideTasks.first(where: { $0.id == id }), task.allowedActions.contains(action) else { return }
        if fromCapsule && task.taskSurface?.actions.contains(where: { $0.id == action && $0.workflow?.usesModel == true }) == true { return }
        switch action {
        case "expand": selectTask(id, expanded: true)
        case "dismiss": foldLibraryCard(id)
        case "source":
            selectedTaskID = id
            clickExpanded = true
            collapsed = false
            webExpanded = true
            onResize?(windowSize)
            onShow?()
        case "calendar":
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(
                at: URL(fileURLWithPath: "/System/Applications/Calendar.app"), configuration: configuration
            ) { [weak self] application, error in
                Task { @MainActor [weak self] in
                    #if DEBUG
                        self?.calendarOpenCheck?(application?.bundleIdentifier == "com.apple.iCal" && error == nil)
                    #endif
                    if error != nil {
                        self?.deliverReply(
                            "Calendar couldn’t be opened. Try opening it from Applications.", kind: .failure, taskID: id
                        )
                    }
                }
            }
        default:
            if task.kind == .timer {
                timerAction(id, action: action)
                return
            }
            if task.kind == .workspace {
                performTaskAction(id, action: action, value: value)
                return
            }
            guard task.kind == .web else { return }
            let controller = browserSessions.page(id)
            let bound = task.plan?.actions?.first { $0.id == action }
            let binding =
                bound?.binding
                ?? (action == "toggle" && task.hasMedia ? PageBinding(action: "media", operation: "toggle") : nil)
            guard let binding else { return }
            if binding.action == "media", let operation = binding.operation,
                ["play", "pause", "toggle", "next"].contains(operation)
            {
                controlMedia(id, operation: operation)
                return
            }
            Task {
                do {
                    var arguments = binding.dictionary
                    if let value { arguments["text"] = value }
                    if externalBrowser && id == browser.id {
                        guard !fromCapsule else { return }
                        _ = try await performBrowserAction(arguments)
                    } else if let controller {
                        let observation = try await controller.observe()
                        guard sideTasks.contains(where: { $0.id == id }) else { return }
                        let checked: BoundCardAction?
                        if let plan = task.plan, let bound {
                            checked = try plan.validatedAction(bound, observation: observation)
                        } else {
                            checked = nil
                        }
                        arguments = try (checked?.binding ?? binding).validated(observation: observation).dictionary
                        if fromCapsule {
                            guard let expected = bound?.compactPageURL, expected == observation["url"] as? String,
                                  bound?.compactLabel != nil, checked?.binding.action == "click" else {
                                throw AppError.message("The source page has changed.")
                            }
                            arguments["expectedPage"] = expected
                        }
                        if let value { arguments["text"] = value }
                        _ = try await controller.action(arguments)
                        if let submit = checked?.submit { _ = try await controller.action(submit.dictionary) }
                    }
                    guard sideTasks.contains(where: { $0.id == id }) else { return }
                    if bound?.revealSource == true && binding.action != "media",
                        selectedTaskID == id, !collapsed, !taskShelfVisible
                    {
                        selectedTaskID = id
                        clickExpanded = true
                        collapsed = false
                        webExpanded = true
                        onResize?(windowSize)
                        onShow?()
                    }
                } catch {
                    guard sideTasks.contains(where: { $0.id == id }) else { return }
                    if let i = sideTasks.firstIndex(where: { $0.id == id }) {
                        sideTasks[i].status = "Control changed. Open page"
                    }
                    deliverReply(
                        "This page control is no longer available. Open its source page to continue.", kind: .failure,
                        taskID: id)
                }
            }
        }
    }
    @discardableResult func addCalendarCard(_ result: [String: Any]) -> UUID? {
        guard result["verified"] as? Bool == true else { return nil }
        let event = result
        var task = SideTask(kind: .calendar, title: event["title"] as? String ?? "Calendar event")
        task.status = result["status"] as? String == "exists" ? "Already in Calendar" : "Added to Calendar"
        task.liveValues = CalendarService.cardState(event)
        task.detail = [event["start"] as? String, event["end"] as? String, event["location"] as? String].compactMap {
            $0
        }.filter { !$0.isEmpty }.joined(separator: "\n")
        task.terminalLabel = task.title + ", " + task.status
        task.expires = Date().addingTimeInterval(10)
        sideTasks.append(task)
        selectedTaskID = task.id
        collapsed = true
        clickExpanded = false
        webExpanded = false
        commitTaskChanges()
        refreshTaskClock()
        onResize?(windowSize)
        onShow?()
        return task.id
    }
    func decorateTask(_ id: UUID) {
        guard !isLiveTest, settings.main.isConfigured, interfaceJobs[id] == nil,
            let task = sideTasks.first(where: { $0.id == id }), task.terminalLabel == nil,
            ![.result, .timer, .calendar].contains(task.kind),
            !["Task failed", "Needs attention"].contains(task.status), !task.generated
        else { return }
        generateTaskInterface(
            id,
            instruction:
                "Create a calm interface for this already running task. Bind changing values to their live fields where shown. Preserve its actions and verified state.")
    }
}
