import Foundation

extension ChatMessage {
    var recallableChoices: [DialogueChoice]? {
        guard !isUser, issueResolved != true, let choices = try? DialogueChoice.validated(replyChoices),
              choices.allSatisfy({ TaskMemory.safe($0.title) && TaskMemory.safe($0.detail) }) else { return nil }
        return choices
    }
}

struct TaskHistoryItem: Identifiable {
    let id: UUID
    let title: String
    let symbol: String
    let preview: String
    let updated: Date
    let state: String
}

extension AppModel {
    var visibleConversation: [ChatMessage] {
        guard let id = conversationTaskID else { return [] }
        return messages.filter { $0.taskID == id }
    }
    var conversationActivity: TaskActivity? {
        guard let id = conversationTaskID else { return nil }
        if let run = runOwning(id) { return .working(progressText(run.activity.isEmpty ? "Starting…" : run.activity)) }
        if queuedTaskRequests.contains(where: { $0.taskID == id }) { return .queued }
        if let task = sideTasks.first(where: { $0.id == id }),
            let state = taskActivity(task), state.isWorking || state == .stopped
        {
            return state
        }
        return nil
    }
    private func inTaskHistory(_ id: UUID) -> Bool {
        work.snapshot.trash?[id] == nil && work.view(id)?.resourceOnly != true
    }
    private var historyConversations: [UUID: [ChatMessage]] {
        var grouped = [UUID: [ChatMessage]]()
        for message in messages {
            if let id = message.taskID { grouped[id, default: []].append(message) }
        }
        return grouped
    }
    var historyChatSelection: [UUID: Set<UUID>] {
        historyConversations.filter { inTaskHistory($0.key) }.mapValues { Set($0.map(\.id)) }
    }
    var taskHistoryItems: [TaskHistoryItem] {
        let grouped = historyConversations
        var tasks = Dictionary(archivedTaskHistory.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        for task in sideTasks { tasks[task.id] = task }
        let ids = Set(tasks.keys).union(grouped.keys)
        return ids.filter { inTaskHistory($0) }.map { id in
            let task = tasks[id]
            let conversation = grouped[id] ?? []
            let active = sideTasks.first { $0.id == id }
            let latest = conversation.last { $0.issueSource == nil }
            return TaskHistoryItem(
                id: id,
                title: task?.title
                    ?? String((conversation.first(where: { $0.isUser })?.text ?? "Earlier conversation").prefix(80)),
                symbol: task?.symbol ?? "bubble.left",
                preview: latest?.text ?? task.flatMap { $0.detail.isEmpty ? nil : $0.detail } ?? settings.commandBarLanguage.text("暂无消息", "No messages yet"),
                updated: latest?.date ?? task?.created ?? .distantPast,
                state: active == nil || work.view(id)?.closed == true ? "Closed" : "Open")
        }.sorted { $0.updated == $1.updated ? $0.id.uuidString < $1.id.uuidString : $0.updated > $1.updated }
    }
    var conversationTitle: String {
        conversationTaskID.map(titleForConversation) ?? userText("任务对话","Task conversation")
    }
    // Disambiguate identical display names only after the destination ID is fixed.
    func conversationTitles(_ items: [TaskHistoryItem]) -> [UUID:String] {
        let groups = Dictionary(grouping:items) { libraryMetadata[$0.id]?.name ?? $0.title }
        var titles = [UUID:String]()
        for (title, rows) in groups {
            if rows.count == 1 { titles[rows[0].id] = title; continue }
            for (index,row) in rows.sorted(by: { $0.id.uuidString < $1.id.uuidString }).enumerated() {
                titles[row.id] = title + " · " + String(index + 1)
            }
        }
        return titles
    }
    func titleForConversation(_ id: UUID) -> String {
        conversationTitles(taskHistoryItems)[id] ?? userText("任务对话","Task conversation")
    }
    var historyContentHeight: Double {
        if conversationTaskID == nil { return min(260, max(140, Double(showingTrash ? (work.snapshot.trash?.count ?? 0) : taskHistoryItems.count) * 58 + 16)) }
        let transcript = visibleConversation.filter { $0.issueSource == nil }
        let estimated = transcript.reduce(60.0) { $0 + Double(max(1, ($1.text.count + 39) / 40)) * 20 + 34 }
        let hasActivity = conversationActivity != nil || transcript.count != visibleConversation.count || !conversationProgress.isEmpty
        return min(330, max(168, estimated + (hasActivity ? 30 : 0)))
    }
    // The deciding request still owns the editor. Keep the exact click until
    // submission detaches, including the message or reminder the user selected.
    func deferNavigation(_ destination: ChatDestination) -> Bool {
        guard dialogue?.deciding == true else { return false }
        pendingNavigation = destination
        resumeParkedCommand(focus: true)
        return true
    }

    func resumeChatNavigation() {
        guard let destination = pendingNavigation, dialogue?.deciding != true else { return }
        // A question, permission prompt or retry owns the newly available bar.
        if destination == .shortcut, selectionConsent != nil || (dialogue != nil && !commandThinking) {
            pendingNavigation = nil
            return
        }
        guard selectionConsent == nil, dialogue?.choices.first?.decision == nil else { return }
        if case .approval = dialogue { return }
        pendingNavigation = nil
        switch destination {
        case .shortcut: selectChat(true, automatic: true)
        case .history: openTaskHistory()
        case .conversation(let id, let message):
            if let message, !messages.contains(where: { $0.id == message && $0.taskID == id }) { return }
            guard taskHistoryItems.contains(where: { $0.id == id }) else { return }
            openTaskConversation(id, showing: message)
        case .reminder(let id):
            if let reminder = reminders.first(where: { $0.id == id }) { openReminder(reminder) }
        }
    }

    func openTaskHistory() {
        if deferNavigation(.history) { return }
        selectChat(true, history: true)
        onCommandResize?(commandWindowHeight)
    }
    func openTaskConversation(_ id: UUID, showing message: UUID? = nil) {
        if deferNavigation(.conversation(id, showing: message)) { return }
        selectChat(true, conversation: id)
        guard conversationTaskID == id, !commandThinking else { return }
        requestedReplyID = message
        scheduleTaskMemory(id, idle: true)
        if dialogue == nil, let last = messages.last(where: { $0.taskID == id }), message == nil || message == last.id,
           !last.isUser, last.issueResolved != true,
           let choices = try? DialogueChoice.validated(last.replyChoices) {
            dialogueTurns = pendingExchanges(for: id, endingAt: last)
            dialogue = .exchange(last.text, choices)
            // A private turn can be shown locally even when it cannot enter model context.
            displayedQuestionID = last.id
        }
        onCommandResize?(commandWindowHeight)
    }

    func barQuestionContext() -> [DialogueTurn] {
        guard !goalConversations.barQuestions.isEmpty else { return [] }
        var pending = goalConversations.barQuestions
        var questions: [ChatMessage] = []
        for message in messages.reversed() {
            guard let id = message.taskID, let anchor = pending.removeValue(forKey:id) else { continue }
            if anchor == message.id, message.replyChoices != nil, message.issueResolved != true,
               work.snapshot.trash?[id] == nil { questions.append(message) }
            if pending.isEmpty { break }
        }
        goalConversations.barQuestions.removeAll()
        var result = [DialogueTurn]()
        for question in questions.reversed() {
            guard let id = question.taskID else { continue }
            let turns = pendingExchanges(for:id, endingAt:question)
            guard !turns.isEmpty else { continue }
            goalConversations.barQuestions[id] = question.id
            result.append(contentsOf:turns)
        }
        return result
    }

    func pendingExchanges(for owner: UUID, endingAt last: ChatMessage) -> [DialogueTurn] {
        guard let group = last.requestID else { return [] }
        let visible = Set(recallableMessages(owner).map(\.id))
        var turns: [DialogueTurn] = []
        var question: ChatMessage?
        for message in messages.reversed() where message.taskID == owner && message.requestID == group {
            guard visible.contains(message.id), TaskMemory.safe(message.text) else { break }
            if let pending = question {
                guard message.isUser, let choices = pending.recallableChoices else { break }
                turns.append(.init(request: message.text, reply: pending.text, messageID: pending.id,
                                   clarificationID: group, choices: choices))
                question = nil
            } else {
                guard !message.isUser, message.replyChoices != nil else { break }
                question = message
            }
        }
        return GoalConversationMemory.bounded(turns.reversed())
    }
    @discardableResult
    func archiveTaskHistory(_ original: SideTask) -> Bool {
        var task = original
        task.prepareForClose(at: Date())
        task.hidden = true
        if task.reading?.phase == .streaming { task.reading?.phase = .stopped }
        var history = archivedTaskHistory.filter { $0.id != task.id }
        history.append(task)
        if persistHistory && !isLiveTest {
            guard let data = try? historyArchive.encoded(history) else { return false }
            preferences.set(data, forKey: "taskHistory.v1")
            guard preferences.data(forKey: "taskHistory.v1") == data else { return false }
        }
        archivedTaskHistory = history
        return true
    }
    func persistTaskHistory() {
        guard persistHistory, !isLiveTest else { return }
        if let data = try? historyArchive.encoded(archivedTaskHistory) { preferences.set(data, forKey: "taskHistory.v1") }
    }
    @discardableResult
    func restoreHistoryTask(_ id: UUID, showCard: Bool = true) -> Bool {
        guard !InstalledProject.removed(in:preferences).contains(id) else { return false }
        guard work.snapshot.trash?[id] == nil, work.view(id)?.resourceOnly != true else { return false }
        if var view = work.view(id) {
            let saved = view
            guard let artifact = work.artifact(view.selected) else { return false }
            do {
                if view.hidden || view.closed == true {
                    view.hidden = false
                    view.closed = nil
                    try work.putView(view)
                }
                if artifact.native != nil, let index = sideTasks.firstIndex(where: { $0.id == id }) {
                    sideTasks[index].hidden = false
                    sideTasks[index].expires = nil
                } else {
                    try projectWorkView(id)
                }
                for result in view.artifacts {
                    guard var resource = work.artifact(result)?.native,
                          !sideTasks.contains(where: { $0.id == resource.id }) else { continue }
                    resource.hidden = work.view(resource.id)?.closed == true
                    sideTasks.append(resource)
                }
            } catch {
                if saved.closed == true || saved.hidden { try? work.putView(saved) }
                lastActionError = error.localizedDescription
                return false
            }
            refreshTaskClock()
            reconcileTasks()
            return showCard ? selectTask(id, expanded: true, preferSource: false) : true
        }
        if let index = sideTasks.firstIndex(where: { $0.id == id }) {
            if sideTasks[index].hidden {
                sideTasks[index].hidden = false
                sideTasks[index].expires = nil
                commitTaskChanges()
                refreshTaskClock()
                reconcileTasks()
            }
        } else {
            guard let item = taskHistoryItems.first(where: { $0.id == id }) else { return false }
            var task =
                archivedTaskHistory.first(where: { $0.id == id }) ?? SideTask(id: id, kind: .result, title: item.title)
            task.prepareForClose(at: Date())
            task.hidden = false
            if task.runtimeState?.phase == .paused { task.status = "Paused" }
            if task.kind == .result {
                task.detail = messages.last(where: { $0.taskID == id && !$0.isUser })?.text ?? task.detail
                task.status = "Saved conversation"
            }
            sideTasks.append(task)
            archivedTaskHistory.removeAll { $0.id == id }
            persistTaskHistory()
            refreshTaskClock()
            commitTaskChanges()
        }
        return showCard ? selectTask(id, expanded: true, preferSource: false) : true
    }
    func deleteHistoryTasks(_ ids: Set<UUID>) async {
        let ids = ids.subtracting(InstalledProject.ids)
        guard !ids.isEmpty, permitsCardDeletion(ids) else { return }
        cancelQueuedRequests { ids.contains($0.taskID) }
        pendingRoutingRequests.removeAll { ids.contains($0.taskID) }
        func ownsTarget(_ run: RequestRun) -> Bool {
            run !== RequestRun.current && run.job != nil && (ids.contains(where: run.owns)
                || (run.context?.owner == nil && run.conversationReference.map(ids.contains) == true))
        }
        // Stop the original owners once. A retained completed task used to
        // satisfy the same loop forever. Never cancel a newly arrived owner.
        let owners = commandRuns.filter(ownsTarget)
        let jobs = owners.compactMap(\.job)
        for run in owners {
            RequestRun.$current.withValue(run) { cancel() }
        }
        if !jobs.isEmpty {
            do {
                try await DecisionLimit.run(seconds: 3) {
                    for job in jobs { await job.value }
                }
            } catch { return }
        }
        guard !Task.isCancelled, !commandRuns.contains(where: ownsTarget), permitsCardDeletion(ids) else { return }
        let records = trashRecords(for: ids)
        guard !records.isEmpty else { return }
        finishHistoryDeletion(Set(records.map(\.id)), recycling: records)
    }

    func finishHistoryDeletion(_ requested: Set<UUID>, recycling records: [TrashedTask] = []) {
        let requested = requested.subtracting(InstalledProject.ids.subtracting(InstalledProject.removed(in:preferences)))
        guard !requested.isEmpty else { return }
        let records = records.filter { requested.contains($0.id) }
        let goals = work.snapshot.goals.values
        let ownGoals = goals.filter { $0.taskID.map(requested.contains) == true }
        let otherResults = Set(goals.filter { $0.taskID.map(requested.contains) == false }.flatMap(\.results))
        let candidates = Set(requested.compactMap(work.view).flatMap(\.artifacts)).union(ownGoals.flatMap(\.results))
        let remaining = work.snapshot.views.values.filter { !requested.contains($0.id) && $0.resourceOnly != true }
        let orphaned = candidates.subtracting(remaining.flatMap(\.artifacts)).subtracting(otherResults)
        let inactive = candidates.subtracting(remaining.filter { $0.closed != true }.flatMap(\.artifacts))
        let resources = orphaned.compactMap { work.artifact($0)?.native?.id }.filter { owner in
            requested.contains(owner) || work.view(owner) == nil || work.view(owner)?.resourceOnly == true
        }
        let ids = requested.union(resources)
        let outputs = orphaned.compactMap { work.artifact($0)?.workflowOutput }
        do {
            try work.deleteHistory(ids, removing: orphaned, recycling: records, pausing: inactive.subtracting(orphaned))
        } catch {
            lastActionError = userText("无法保存，任务已保留。", "Could not save. The task was kept.")
            return
        }
        invalidateTransfers(ids)
        preferences.set(ids.map(\.uuidString), forKey: "pendingTaskDeletion.v1")
        sessions.removeTasks(ids)
        recentSessions = sessions.entries
        if records.isEmpty { outputs.forEach(attachmentStore.discard) }
        for id in ids { removePresentation(id) }
        if let selectedTaskID, ids.contains(selectedTaskID), !taskShelfVisible { collapse() }
        for id in inactive { releaseClosedResult(id) }
        let removed = ids.filter { work.view($0)?.resourceOnly != true }
        let closingPages = sideTasks.filter { $0.kind == .web && removed.contains($0.id) }.map(\.id)
        for id in ids {
            if removed.contains(id) { stopTaskActions(id) }
            shelfArchive.remove(id)
            historyArchive.remove(id)
            if removed.contains(id) { clearPendingTimerAlarm(for: id) }
        }
        sideTasks.removeAll { removed.contains($0.id) }
        for id in ids.subtracting(removed) { try? projectWorkView(id) }
        archivedTaskHistory.removeAll { ids.contains($0.id) }
        taskOrder.removeAll(where: ids.contains)
        taskAliases = taskAliases.filter { !ids.contains($0.key) && !ids.contains($0.value) }
        for id in closingPages { closeWebTask(id) }
        if let id = handoffSource?.taskID, ids.contains(id) { handoffSource = nil }
        if let owner = feedback?.taskID, ids.contains(owner) { dismissFeedback() }
        removeReminders { ids.contains($0.owner) }
        for id in ids { eraseConversationData(id) }
        persistTaskHistory()
        commitTaskChanges()
        refreshTaskClock()
        reconcileTasks()
        do {
            try deleteAttachments(for: ids.filter { work.snapshot.trash?[$0] == nil })
            preferences.removeObject(forKey: "pendingTaskDeletion.v1")
        } catch { lastActionError = error.localizedDescription }
        if let id = conversationTaskID, ids.contains(id) {
            conversationTaskID = nil
            command = ""
            openTaskHistory()
        }
    }
    func persistConversation() {
        guard persistHistory, !isLiveTest else { return }
        if let data = try? JSONEncoder().encode(messages) {
            preferences.set(data, forKey: "conversation.v1")
        }
    }
    @discardableResult
    func appendMessage(_ text: String, isUser: Bool, taskID: UUID? = nil, requestID: UUID? = nil, verifiedMemoryResult: Bool = false, excludedFromRecall: Bool = false, commandApplication: String? = nil, references: [DocumentReference]? = nil, receipt: GoalReceipt? = nil, replyChoices: [DialogueChoice]? = nil, projectChoices: [Int: ProjectChoice]? = nil) -> UUID {
        var message = ChatMessage(taskID: taskID ?? UUID(), requestID: requestID, text: text, isUser: isUser)
        message.receipt = receipt
        message.replyChoices = replyChoices
        message.projectChoices = projectChoices
        message.excludedFromRecall = excludedFromRecall ? true : nil
        message.references = references?.isEmpty == false ? references : nil
        message.commandApplication = commandApplication
        message.verifiedMemoryResult = verifiedMemoryResult ? true : nil
        let owned = messages.filter { $0.taskID == message.taskID }
        let retained = Set(owned.suffix(499).map(\.id))
        if let id = message.taskID, owned.count >= 500 {
            var ledger = taskMemoryLedger(id)
            if !ledger.coverageGap, owned.contains(where: { $0.pendingReminder == nil && !retained.contains($0.id) && !ledger.processed.contains($0.id) }) {
                ledger.coverageGap = true
                _ = saveTaskMemory(ledger, task: id)
            }
        }
        messages = messages.filter { $0.taskID != message.taskID || $0.pendingReminder != nil || retained.contains($0.id) } + [message]
        if let id = message.taskID { scheduleTaskMemory(id) }
        return message.id
    }
    func associateMessages(requestID: UUID, messageID: UUID?, taskID: UUID) {
        let prior = messageID.flatMap { mid in messages.first(where: { $0.id == mid })?.requestID }
        var updated = messages
        for index in updated.indices {
            let message = updated[index]
            guard message.id == messageID || message.requestID == requestID ||
                  (prior != nil && message.requestID == prior) else { continue }
            updated[index].taskID = taskID
            updated[index].requestID = requestID
        }
        messages = updated
        scheduleTaskMemory(taskID)
    }
    func taskInterpretationContext(_ id: UUID, excluding latest: String) -> [[String: String]] {
        recallableMessages(id).filter { $0.text != latest }.suffix(6).map {
            [
                "role": $0.isUser ? "user" : "assistant", "text": String($0.text.prefix(500)),
                "sentAt": ISO8601DateFormatter().string(from: $0.date),
            ]
        }
    }
    func taskConversation(_ id: UUID?, includeOriginal: Bool = false) async -> [[String: Any]] {
        guard let id else { return [] }
        scheduleTaskMemory(id)
        return await recalledTaskConversation(id, query: activeRequest?.input ?? "", excluding: activeRequest?.id, includeOriginal: includeOriginal)
    }
    func submitTaskRequest(_ text: String, taskID: UUID, messageID: UUID? = nil, prepared: PreparedRequest? = nil,
                           sourceMaterial: SubmittedMaterial? = nil, goal:GoalSubmission? = nil, initialCall:ModelProposal? = nil) {
        func reject(_ reason: String) {
            RequestTrace.current?.fail()
            deliverReply(reason, kind: .failure, taskID: taskID)
            if let messageID { finishCommandDelivery(messageID, failure: reason) }
        }
        guard restoreHistoryTask(taskID, showCard: false) else {
            reject(PipelineFailure.targetUnavailable.localizedDescription)
            return
        }
        if let owner = runOwning(taskID) {
            // Serialize separate, model-bound program edits. Follow-up steering
            // and operations without this binding keep their existing semantics.
            var edit: UUID?
            if owner.isEditingCard(taskID), prepared?.explicitSelection == true,
               prepared?.target == taskID, goal?.resume == nil,
               let goals = goal?.deliveries, goals.count == 1,
               goals[0].evidence == .project, goals[0].operation == nil,
               let binding = goals[0].binding, work.view(taskID)?.selected == binding.artifact,
               goals[0].canBind(binding.artifact,revision:binding.revision,in:work) {
                edit = binding.artifact
            }
            if owner.stopping || owner.codexWorkspaceID != nil || edit != nil {
                queuedTaskRequests.append(TaskUserRequest(taskID: taskID, text: text, messageID: messageID, prepared: prepared, sourceMaterial: sourceMaterial, goal:goal, queuedEdit:edit, trace:RequestTrace.current?.handoff()))
            } else {
                RequestRun.$current.withValue(owner) {
                    if let request = activeRequest {
                        do {
                            let submission = messages.first { $0.id == messageID }
                            guard messageID == nil || submission != nil else { throw PipelineFailure.targetUnavailable }
                            try owner.bindSubmission(submission)
                            associateMessages(requestID: request.id, messageID: messageID, taskID: taskID)
                            activeRequest?.submittedTaskID = taskID
                            if let messageID { activeRequest?.messageID = messageID }
                            owner.sourceMaterial = sourceMaterial
                            owner.activityTitle = submission?.text ?? text
                            if let trace = RequestTrace.current, trace !== owner.trace {
                                owner.trace?.fail()
                                owner.trace = trace.handoff()
                            }
                            agent.steer(text, prepared: prepared)
                        } catch { reject(error.localizedDescription) }
                    } else {
                        reject(PipelineFailure.targetUnavailable.localizedDescription)
                    }
                }
            }
            return
        }
        startCommand(text, taskID: taskID, receivedAt: Date(), messageID: messageID, prepared: prepared,
                     sourceMaterial: sourceMaterial, submission:goal, initialCall:initialCall)
    }
}

extension AppModel {
    func userText(_ chinese: String, _ english: String) -> String {
        settings.commandBarLanguage.text(chinese, english)
    }
    func routingContext(explicit: UUID?, excluding: UUID? = nil) -> [[String: Any]] {
        let known = Set(sideTasks.map(\.id) + archivedTaskHistory.map(\.id))
        let history = taskHistoryItems.filter {
            $0.id != excluding && known.contains($0.id) && (explicit == nil || $0.id == explicit)
        }
        let events = routingEvents()
        let available = Set(sideTasks.filter { $0.terminalLabel == nil }.map(\.id))
        let items =
            (history.filter { available.contains($0.id) }
            + history.filter { !available.contains($0.id) }).prefix(16)
        return items.map { item in
            let task =
                (sideTasks.first(where: { $0.id == item.id }) ?? archivedTaskHistory.first(where: { $0.id == item.id })).map(modelTaskDescription)
            let recent =
                (available.contains(item.id) || explicit == item.id ? recallableMessages(item.id) : [])
                .suffix(4).map {
                    ["role": $0.isUser ? "user" : "assistant", "text": String($0.text.prefix(500))]
                }
            return [
                "id": item.id.uuidString, "title": task?.title ?? item.title, "kind": task?.kind.rawValue ?? "result",
                "status": task?.status ?? "Archived", "lifecycle": item.state, "terminal": task?.terminalLabel != nil,
                "availability": available.contains(item.id) ? "available" : "archived",
                "media": task?.isMediaTask ?? false, "playing": task?.playing ?? false,
                "recentEvents": events[item.id] ?? [], "selected": item.id == selectedTaskID,
                "activity": task?.isMediaTask == true
                    ? "media playback" : task?.taskSurface?.apiData?.card?.kind.rawValue ?? "see intent",
                "lastConversationAt": ISO8601DateFormatter().string(from: item.updated), "recent": recent,
                "intent": String((task?.intent ?? "").prefix(240)),
            ]
        }
    }
    func routeGlobalMessage(_ text: String, messageID: UUID, draftID: UUID) {
        guard globalRoutingTask == nil else {
            guard pendingRoutingRequests.count < 8 else {
                deliverReply(
                    "Several requests are waiting. Please try again shortly.", kind: .information, taskID: draftID)
                return
            }
            pendingRoutingRequests.append(TaskUserRequest(taskID: draftID, text: text, messageID: messageID, isNewTask: true))
            return
        }
        routingMessage = "Finding the right task…"
        routingRequest = TaskUserRequest(taskID: draftID, text: text, messageID: messageID, isNewTask: true)
        globalRoutingTask = Task {
            defer {
                globalRoutingTask = nil
                routingRequest = nil
                routingMessage = ""
                if !pendingRoutingRequests.isEmpty {
                    let next = pendingRoutingRequests.removeFirst()
                    DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
                        routeGlobalMessage(next.text, messageID: next.messageID!, draftID: next.taskID)
                    }
                }
            }
            do {
                let router = AgentController(model: self)
                #if DEBUG
                    router.interpretationOverride = agent.interpretationOverride
                    router.placementCompletionOverride = agent.placementCompletionOverride
                    router.completionOverride = agent.completionOverride
                #endif
                let (fast, resolved) = try await DecisionLimit.run(seconds: 35) { [self] in
                    let fast = await prepareFastRequest(text, explicit: nil)
                    router.preparedRequest = fast
                    let intent = try await router.understand(text, key: nil, globalRouting: true)
                    return (fast, intent)
                }
                var intent = resolved
                var transfer = PreparedRequest(text: text, intent: intent, triage: fast.triage, model: self)
                try Task.checkCancellation()
                guard messages.contains(where: { $0.id == messageID }) else { return }
                if let original = intent.targetTaskID.flatMap(UUID.init(uuidString:)) {
                    let current = resolvedTaskID(original)
                    intent.targetTaskID = current.uuidString
                    if current != original {
                        transfer = PreparedRequest(text: text, intent: intent, triage: nil, model: self)
                    }
                }
                if let question = intent.clarificationQuestion {
                    deliverReply(question, kind: .needsInput, taskID: draftID, options: intent.clarificationOptions)
                    return
                }
                if let target = intent.targetTaskID {
                    guard let id = UUID(uuidString: target), restoreHistoryTask(id, showCard: false) else {
                        throw PipelineFailure.targetUnavailable
                    }
                    submitTaskRequest(text, taskID: id, messageID: messageID, prepared: transfer)
                } else {
                    startCommand(text, messageID: messageID, prepared: transfer)
                }
            } catch {
                if !Task.isCancelled, messages.contains(where: { $0.id == messageID }) {
                    deliverReply(friendlyFailure(error), kind: .failure, taskID: draftID)
                }
            }
        }
    }
    func recordProgress(_ text: String) {
        guard !text.isEmpty, let request = activeRequest else { return }
        let display = progressText(text)
        var entries = requestProgress[request.id] ?? []
        if entries.last != display { entries.append(display) }
        requestProgress[request.id] = Array(entries.suffix(12))
        if requestProgress.count > 40, let old = requestProgress.keys.first(where: { $0 != request.id }) {
            requestProgress[old] = nil
        }
    }
    func progressText(_ text: String) -> String {
        let labels = [
            "Thinking…": "Choosing the next step…", "Opening page…": "Opening the source…",
            "Reading page…": "Checking the latest content…", "Working on page…": "Updating the page…",
            "Building controls…": "Preparing controls…", "Updating your request…": "Got it — adjusting…",
        ]
        return labels[text] ?? text
    }
    var conversationProgress: [String] {
        guard let id = conversationTaskID else { return [] }
        let request =
            runOwning(id)?.context?.id ?? messages.last(where: { $0.taskID == id && $0.requestID != nil })?.requestID
        return request.flatMap { requestProgress[$0] } ?? []
    }
    func friendlyFailure(_ failure: Error) -> String {
        let limit = failure as? RecoveryLimit
        let error = limit?.cause ?? failure
        if error is ExplorationLimit {
            return userText("已达到本次探索上限，剩余任务尚未完成。","The exploration limit was reached. Outstanding work is incomplete.")
        }
        if error is UnavailableExecutable {
            return userText("在允许的目录中找不到可用程序，未执行这一步。","The program was unavailable in the permitted directories. This step did not run.")
        }
        if let stop = error as? ProviderStop { return stop.message(settings.commandBarLanguage) }
        if let failure = error as? ModelSpendFailure { return failure.message(settings.commandBarLanguage) }
        if let layout = error as? CardLayoutFailure {
            switch layout {
            case .unchanged: return userText("生成的布局和原来一样，所以没有替换原卡。可以继续指定想改的部分。", "The proposed layout was unchanged. Your original card is intact. Specify which part to change.")
            case .controls: return userText("新版隐藏了必要的输入框或操作按钮，无法正常使用。已保留原卡，请重试。", "The new design lost a required input or action. The previous card is intact. Please retry.")
            case .output: return userText("新版没能显示处理结果，已保留原卡和数据。可以继续调整结果区。", "The new layout hid the result. The previous card and data are intact. Try changing the result area.")
            case .rendering: return userText("新版在本机预览时加载失败，已保留原卡。请重试。", "The new layout failed to load locally. The previous card is intact. Please retry.")
            }
        }
        if let change = error as? InterfaceNeedsExecution {
            if let reason = change.missing {
                return reason + userText(" 原卡已保留，可以继续补充需要的数据或操作。", " Your card is intact. You can specify what to add here.")
            }
            return userText("当前卡片没有提供这次改版需要的数据或操作，只改布局做不到。原卡已保留，可以在这里继续说明要新增的内容。",
                            "This layout needs data or actions the card doesn't provide. Your card is unchanged. Describe what to add here.")
        }
        if let blocker = error as? TaskBlocker { return blocker.reason }
        if let failure = error as? CardModelFailure { return failure.localizedDescription }
        if let service = error as? ModelServiceFailure {
            switch service.status {
            case 401, 403: return userText("模型服务拒绝了连接，请在「模型」设置中核对访问权限。", "The model service denied access. Check its credentials in Models.")
            case 429: return userText("模型服务暂时限制了请求，可以稍后再试，或在「模型」设置中检查额度。", "The model service is limiting requests. Try again later or check your quota in Models.")
            default: return userText("这次模型服务没有完成响应，可以稍后再试。", "The model service couldn't complete the request. Please try again later.")
            }
        }
        if let page = error as? PageActionFailure {
            switch page {
            case .pageChanged, .elementGone, .bindingChanged, .missingTarget:
                return userText("网页内容已变化或找不到原来的控件，无法继续操作。", "The page changed or the original control could not be located.")
            case .disabled:
                return userText("网页上的目标控件处于禁用状态，无法操作。", "The control on the page is disabled.")
            case .notEditable:
                return userText("网页上的目标区域不能输入文字，未能填入内容。", "The selected part of the page is not an editable field.")
            case .noForm:
                return userText("网页上没有可提交的表单，未能提交内容。", "There was no form to submit on the page.")
            }
        }
        if error is PageReadUnavailable {
            return userText("网页没有及时返回可读取的内容，无法确认操作结果。", "The page didn’t return readable content in time to confirm the result.")
        }
        let field = ((error as? ToolArgumentError) ?? ToolArgumentError.decoding(error))?.path
        if field == "$.goal" {
            switch (error as? ToolArgumentError)?.reasonCode {
            case "project_version_changed":
                return userText("卡片已有新版，这次修改没有覆盖它。", "The card has a newer version. This edit did not overwrite it.")
            case "already_verified","goal_already_delivered":
                return userText("这一步已完成，没有重复执行。", "This step was already completed and wasn’t repeated.")
            default:
                return userText("无法确认这一步对应的目标，已暂停执行。", "I couldn’t confirm which requested result this step belongs to, so I stopped.")
            }
        }
        if field == "$.delivery" {
            return userText("暂时无法确认任务是否全部完成。请先查看已有结果，避免重复操作。", "I couldn’t confirm that everything finished. Check the result before repeating the operation.")
        }
        if field?.hasPrefix("$.scene") == true {
            return userText("画面没能正常绘制。按 → 恢复原话再试。", "The drawing did not render. Press → to restore your request and retry.")
        }
        if field == "$.reply" {
            return userText("模型没有给出可安全显示的具体说明。原请求已保留，可以重试。", "The model didn’t provide an explanation safe to display. Your request is saved for retry.")
        }
        if let source = error as? SourceReadFailure, let status = source.accessStatus {
            return userText("数据来源拒绝了访问（HTTP \(status)），没能读取所需内容。", "The source denied access (HTTP \(status)), so the requested data could not be read.")
        }
        if error is SourceReadFailure || field?.hasPrefix("$.source") == true {
            return userText("未能从数据来源读取并核实所需内容。", "I couldn’t read and verify the requested data from the source.")
        }
        if field == "$.appEdit.base" {
            return userText("这次修改引用了过期的草稿，卡片保持原样。", "This edit referred to an outdated draft. Your card is unchanged.")
        }
        if field?.hasPrefix("$.appEdit.edits") == true {
            switch (error as? ToolArgumentError)?.reasonCode {
            case "fragment_ambiguous":
                return userText("有多处相同的代码，无法确定该改哪一处。卡片保持原样。", "Several code fragments matched. Your card is unchanged.")
            case "section_conflict":
                return userText("同一段代码收到了冲突的修改，卡片保持原样。", "Two edits conflicted in the same section. Your card is unchanged.")
            default:
                return userText("找不到要修改的代码片段，卡片保持原样。", "The code fragment to change could not be located. Your card is unchanged.")
            }
        }
        if let check = error as? ToolArgumentError, let issue = check.checkFailure {
            let step = check.checkStep.map { userText("第 \($0) 步检查未通过。", "Check \($0) failed. ") } ?? ""
            let detail = check.reasonCode == "sample_encoding"
                ? userText("测试文件编码无效。", "The test file encoding is invalid.")
                : userText(issue.chineseMessage, issue.message)
            return step + detail + userText("原请求已保留。", " Your request is saved.")
        }
        if field?.hasPrefix("$.app.checks") == true || field?.hasPrefix("$.appEdit.checks") == true {
            return userText("卡片的测试步骤格式有误，未应用这次改动。原请求已保留。", "The card’s test steps were invalid. The change was not applied. Your request is saved.")
        }
        if field?.hasPrefix("$.checks") == true || error is TaskCodeError {
            return userText("卡片的计算或操作没有通过测试，未交付这版工具。", "The card’s calculation or action failed its checks. This version wasn’t delivered.")
        }
        if field?.hasPrefix("$.markup") == true || error as? PipelineFailure == .presentation {
            return userText("生成的界面未通过布局或控件检查，原内容已保留。", "The generated layout or controls failed validation. Your previous work is preserved.")
        }
        if error is ToolArgumentError || (limit != nil && !(error is URLError) && !(error is PipelineFailure) && !(error is ModelAccessError)) {
            switch limit?.tool {
            case "publish_files", "write_document", "workspace_files":
                return userText("文件还没有交付到指定位置。","The file has not reached the requested destination.")
            case "handoff_codex":
                return userText("Codex 尚未接收这项目标。","Codex has not received this goal.")
            case "read_value", "query_api", "build_data_tool", "inspect_api":
                return userText("数据来源的结果未通过核对，无法确认读数。", "The source result didn’t pass validation, so I couldn’t confirm the reading.")
            case "present_ui", "compose_ui", "present_results", "reuse_saved_ui", "reuse_ui":
                return userText("卡片未通过检查，原请求已保留。", "The card failed validation. Your request is saved.")
            case "navigate", "observe", "screenshot":
                return userText("未能打开或读取所需网页，无法获取后续操作需要的内容。", "I couldn’t load or read the page needed for the next step.")
            case "act", "control_media":
                return userText("网页操作没有返回可确认的结果。为避免重复执行，已暂停。", "I couldn’t confirm the result of the page action and stopped to avoid repeating it.")
            case "finish" where field == nil:
                return userText("模型尝试结束任务，但没有提供可核实的完成结果。原请求已保留。", "The model tried to finish without a verifiable result. Your request is saved.")
            default:
                return field != nil
                    ? userText("模型给出的操作参数不符合工具要求，未能执行这一步。", "The model’s parameters didn’t match the tool’s requirements, so this step couldn’t run.")
                    : userText("这一步修正后仍未通过检查，已停止自动重试。", "This step still failed after correction. Automatic retries stopped.")
            }
        }
        if error.localizedDescription.contains("Looping is unavailable") {
            return userText(
                "当前播放器暂不支持单曲循环，播放保持不变。",
                "This player doesn't currently support repeating this track. Playback is unchanged.")
        }
        if error as? PipelineFailure == .targetUnavailable {
            return userText(
                "没找到之前那个任务。告诉我想继续什么，我会重新接上。", "I couldn't find that task. Tell me what you'd like to pick up.")
        }
        if let failure = error as? PipelineFailure { return failure.localizedDescription }
        if error is URLError {
            return userText(
                "连接暂时中断了，你的内容已保留。稍后可以重试。", "The connection dropped. Your work is saved, so you can try again shortly.")
        }
        return error.localizedDescription
    }
    func editTaskList() {
        taskShelfVisible = true
    }
    func endTask(_ id: UUID, action: RequestIntent.TaskAction) async throws -> String {
        guard let task = sideTasks.first(where: { $0.id == id }) else { throw PipelineFailure.targetUnavailable }
        if let view = work.view(id), let artifact = work.artifact(view.selected) {
            if let native = artifact.native, native.id != id { return try await endTask(native.id,action:action) }
            journalQueue[artifact.id] = nil
            workJobTokens[artifact.id] = nil
            workJobs.removeValue(forKey:artifact.id)?.cancel()
            if artifact.definition.runtime != nil {
                taskRuntime.control(artifact.id, operation: "stop")
            } else {
                _ = work.update(artifact.id,expecting:artifact.revision) { $0.status = "Stopped" }
            }
            projectWorkResult(artifact.id)
        }
        if task.kind == .calendar && action == .cancel {
            return userText(
                "这个日程已经写入日历。结束这里的任务不会删除它，请在日历中取消。",
                "This event is already in Calendar. Closing this task won't delete it; cancel the event in Calendar.")
        }
        if let controller = liveBrowsers.first(where: { $0.id == id }) {
            controller.setUserPlaybackPaused(true, origin: "task_ended")
            await controller.applyPlaybackPolicy()
            let state = try await controller.observe()
            guard state["playing"] as? Bool != true else {
                throw AppError.message(userText("播放还没停下来，请再试一次。", "Playback hasn't stopped yet. Please try again."))
            }
        }
        stopTaskActions(id)
        taskRuntime.detach(id)
        taskRevisions.invalidate(id)
        adaptive.suspendAutomaticUpdates(id)
        cancelQueuedRequests { $0.taskID == id }
        guard let i = sideTasks.firstIndex(where: { $0.id == id }) else { throw CancellationError() }
        let cancelled = action == .cancel
        let label = cancelled ? "Cancelled" : "Finished"
        clearPendingTimerAlarm(for: id)
        sideTasks[i].terminalLabel = task.title + ", " + label
        sideTasks[i].status = label
        sideTasks[i].deadline = nil
        sideTasks[i].playing = false
        sideTasks[i].finished = true
        sideTasks[i].hidden = false
        sideTasks[i].completedAt = Date()
        sideTasks[i].runtimeState?.phase = .stopped
        sideTasks[i].expires = Date().addingTimeInterval(10)
        commitTaskChanges()
        refreshTaskClock()
        onResize?(windowSize)
        onShow?()
        return userText(
            "好的，" + task.title + (cancelled ? "已取消。" : "已结束。"), task.title + " is " + label.lowercased() + ".")
    }
}
