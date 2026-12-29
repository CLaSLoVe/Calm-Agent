import Combine
import SwiftUI
import WebKit

// One Return owns its inputs through the first model call. Reopening the bar
// changes where feedback goes, never what this submission can operate on.
@MainActor
final class BarSubmission {
    let id: UUID
    let text: String
    let owner: UUID?
    var turns: [DialogueTurn]
    private(set) var detached = false
    private(set) var fileOwner: UUID?
    let source: UUID?
    let files: [LocalAttachment]

    init(id: UUID, text:String, turns:[DialogueTurn], snapshot:CommandSnapshot) {
        self.id = id
        self.text = text
        self.turns = turns
        owner = snapshot.owner
        source = snapshot.attachmentSource
        files = snapshot.localFiles
    }

    func detach(in model:AppModel) throws {
        if !files.isEmpty && owner == nil {
            try model.transferAttachments(files,from:source,to:id)
            fileOwner = id
        }
        detached = true
    }

    // Permission prompts and source review use the single interactive editor.
    // They may resume only after the newer session has ended.
    func resumeReview(in model:AppModel, before deadline:TimeInterval) async throws {
        guard detached else { return }
        while model.commandSessionActive || model.suspendedBar != nil || !model.command.isEmpty ||
                model.dialogue != nil || model.selectionConsent != nil || model.composerMarked || model.voiceInput.active {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for:.milliseconds(100))
        }
        try Task.checkCancellation()
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
        guard let action = model.directActions.removeValue(forKey:id) else { throw CancellationError() }
        detached = false
        model.barMode = owner.map(AppModel.BarMode.reply) ?? (source == AppModel.newTaskDraft ? .newTask : .automatic)
        model.conversationHistoryVisible = owner != nil
        model.commandParked = true
        model.command = text
        model.dialogueTurns = turns
        model.commandActivity = action.activity
        model.dialogueJob = action.job
        model.dialogue = .choosingDelivery
    }
}

@MainActor
extension AppModel {
    private static let selectionAccessKey = "selectionAllowedOrigins.v1"

    var selectionRecipients: [String] {
        guard predictionEngine.selectionAvailable else { return [] }
        return preferences.stringArray(forKey: Self.selectionAccessKey) ?? []
    }

    var selectionOrigin: String? {
        guard let url = settings.mainConnection.endpoint.completionURL,
              let scheme = url.scheme, let host = url.host?.lowercased() else { return nil }
        let port = url.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    var canShareSubmittedSelection: Bool {
        predictionEngine.canShareSelection || selectionOrigin.map(selectionRecipients.contains) == true
    }

    func rememberSelectionAccess(_ origin: String) {
        guard predictionEngine.selectionAvailable, !selectionRecipients.contains(origin) else { return }
        preferences.set(selectionRecipients + [origin], forKey: Self.selectionAccessKey)
        objectWillChange.send()
    }

    func revokeSelectionAccess(_ origin: String) {
        guard predictionEngine.selectionAvailable else { return }
        if origin == selectionOrigin && predictionEngine.canShareSelection { predictionEngine.anticipate = false }
        preferences.set(selectionRecipients.filter { $0 != origin }, forKey: Self.selectionAccessKey)
        objectWillChange.send()
    }

    func delegatedWorkspace(_ id: UUID) -> UUID? {
        (sideTasks.first { $0.id == id } ?? archivedTaskHistory.first { $0.id == id })?.codexWorkspaceID
    }

    @TaskLocal static var commandSubmittedAt: TimeInterval?

    func sendCommand(forceNewTask: Bool = false, confirming: SelectionConsent? = nil, remember: Bool = false, answering: UUID? = nil,
                     fileInput: CommandSnapshot.FileInput = .editor) {
        let start = ProcessInfo.processInfo.systemUptime
        Self.$commandSubmittedAt.withValue(start) {
            DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
                dispatchCommand(forceNewTask: forceNewTask || barMode == .newTask, confirming: confirming, remember: remember, answering: answering, fileInput: fileInput)
            }
        }
    }

    private func dispatchCommand(forceNewTask: Bool, confirming: SelectionConsent?, remember: Bool, answering: UUID?, fileInput: CommandSnapshot.FileInput) {
        let submittedAt = Date()
        if case .approval = dialogue { return }
        if commandThinking { return }
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty, let index = dialogueIndex { chooseDialogue(index); return }
        guard !text.isEmpty else { return }
        if !forceNewTask, confirming == nil, pendingSource == nil,
           dialogue?.choices.first?.decision == nil, let index = acceptedDialogueIndex, let id = displayedQuestionID {
            guard let question = messages.first(where:{ $0.id == id && !$0.isUser }),
                  question.issueResolved != true, question.replyChoices == dialogue?.choices,
                  messages.last(where:{ $0.taskID == question.taskID })?.id == id else {
                showCommandFailure(settings.commandBarLanguage.text("选项已过期，请重新选择。", "This choice expired. Select it again."))
                return
            }
            if let project = question.projectChoices?[index] {
                let owner = conversationTaskID
                let trace = requestObserver?.send(command)
                dialogue = .thinking
                dialogueJob = RequestTrace.task(trace) { [self] in
                    guard !Task.isCancelled else { return }
                    guard pendingCommandUnedited else {
                        dialogue = nil
                        resumeParkedCommand()
                        refreshCommandSuggestions()
                        return
                    }
                    guard ProjectChoice(project.id,in:self,control:project.control) == project,
                          messages.last(where:{ $0.taskID == question.taskID })?.id == id else {
                        showCommandFailure(settings.commandBarLanguage.text("原项目已变化，请重新选择。", "The original project changed. Select it again."))
                        return
                    }
                    if let control = project.control {
                        do {
                            try applyControl(control,to:project.id,at:submittedAt,trace:trace)
                            _ = commitCommand(text,owner:project.id,restoreFocus:false)
                        } catch {
                            showCommandFailure(error.localizedDescription)
                        }
                    } else {
                        await showExistingProject(project.id,text:text,owner:owner,submission:nil)
                    }
                }
                return
            }
        }
        guard canSubmitWithModel() else { return }
        if let token = dialogue?.choices.first?.decision {
            if let index = acceptedDialogueIndex, !forceNewTask, confirming == nil, pendingSource == nil {
                chooseDialogue(index)
                return
            }
            if !forceNewTask, confirming == nil, pendingSource == nil,
               reviseSuspendedGoal(token,text:text) { return }
            resolveStrategyChoice(token,accept:false)
        }
        if let pending = pendingSource {
            guard let confirming, confirming == selectionConsent else { return }
            guard confirming.origin == selectionOrigin else {
                selectionConsent = SelectionConsent(origin: selectionOrigin, count: confirming.count, preview: confirming.preview)
                return
            }
            if pending.selection != nil {
                guard let id = pending.selectionID, predictionEngine.containsSelection(id) else {
                    selectionConsent = nil
                    showCommandFailure(settings.commandBarLanguage.text("选区已变化，请重新选择。", "The selection changed. Select the text again."))
                    return
                }
                if remember, let origin = confirming.origin { rememberSelectionAccess(origin) }
            }
            RequestTrace.$current.withValue(pending.trace) {
                selectionConsent = nil
                pending.resume()
            }
            return
        }
        guard confirming == nil else { return }
        let owner = forceNewTask ? nil : conversationTaskID
        if owner == nil && !predictionEngine.canSubmit() { return }
        let trace = requestObserver?.send(command)
        #if DEBUG
        if isLiveTest && commandUnderstandingCheck == nil && commandToolCheck == nil && !CommandLine.arguments.contains("--allow-live-services") {
            let id = owner ?? UUID()
            let message = commitCommand(text, owner: id)
            RequestTrace.$current.withValue(trace) {
                if let owner { submitTaskRequest(text, taskID: owner, messageID: message) }
                else if busy && !forceNewTask {
                    routeGlobalMessage(text, messageID: message, draftID: id)
                } else { startCommand(text, messageID: message, forceNewTask: forceNewTask) }
            }
            return
        }
        #endif
        if forceNewTask { dialogueTurns = [] }
        let answerDisplay = commandSubmissionDisplay?() ?? pointerDisplay
        voiceInput.cancel()
        dialogue = .choosingDelivery
        dialogueJob = RequestTrace.task(trace) { [self] in
            var entry: BarSubmission?
            defer {
                if let entry {
                    if decidingSubmission === entry { decidingSubmission = nil }
                    if entry.detached {
                        directActions[entry.id] = nil
                        if Task.isCancelled, let owner = entry.fileOwner, !attachments(for:owner).isEmpty,
                           !messages.contains(where:{ $0.taskID == owner }) {
                            let mid = recordSubmission(entry.text,owner:owner,submission:entry)
                            rememberRetry(entry.text,for:owner,source:mid)
                        }
                    }
                }
            }
            do {
                await barContext.awaitCapture()
                let accepted = fileInput == .editor && owner == nil && attachments(for: commandAttachmentTarget).isEmpty ? predictionEngine.submissionContext(forced: forceNewTask) : nil
                try Task.checkCancellation()
                var snapshot = accepted ?? CommandSnapshot(self, owner: owner, forced: forceNewTask, fileInput: fileInput)
                snapshot.receivedAt = submittedAt
                snapshot.includeSavedProjects(self)
                let questions = owner == nil && !forceNewTask && answering == nil ? barQuestionContext() : []
                let (ticket,history)=goalConversations.begin(owner.map(GoalConversationMemory.Owner.task) ?? .bar,
                    draft:questions + dialogueTurns,new:forceNewTask,existing:Set(messages.map(\.id)))
                let selected: GoalSubmission.ConversationDestination?
                if let answering {
                    guard let question = messages.first(where: { $0.id == answering && !$0.isUser }),
                          let thread = question.taskID, question.id == history.last?.messageID,
                          messages.last(where: { $0.taskID == thread })?.id == answering,
                          question.replyChoices != nil, question.issueResolved != true else { throw PipelineFailure.targetUnavailable }
                    selected = .init(task:thread,message:answering)
                } else { selected = nil }
                let goal = GoalSubmission(request:text,history:history,conversation:ticket,
                                          answerDisplay:answerDisplay,conversationDestination:selected)
                let submitted = BarSubmission(id:commandActivity?.id ?? UUID(),text:text,turns:dialogueTurns,snapshot:snapshot)
                entry = submitted
                snapshot.submission = submitted
                decidingSubmission = submitted
                if pendingNavigation == .shortcut { selectChat(true,automatic:true) }
                let captured = snapshot
                let deadline = DecisionLimit.end(after:50)
                let credential = verifiedModelKey
                let decision: CommandDecision
                do {
                    decision = try await DecisionLimit.run(seconds: 50) { [self] in
                        try await goal.firstStep(in:self,snapshot:captured)
                    }
                } catch let failure as ModelServiceFailure where [401, 403].contains(failure.status) {
                    try Task.checkCancellation()
                    if let credential { rejectModelKey(credential) }
                    throw ModelKeyIssue.rejected
                }
                try Task.checkCancellation()
                if decidingSubmission === submitted { decidingSubmission = nil }
                guard submitted.detached || pendingCommandUnedited else {
                    dialogue = nil
                    resumeParkedCommand()
                    refreshCommandSuggestions()
                    return
                }
                let bound = try snapshot.binding(decision, submission:text)
                if submitted.detached {
                    for id in decision.requestedSources.compactMap({ bound.sources[$0]?.selectionID }) where !predictionEngine.containsSelection(id) {
                        throw AppError.message(settings.commandBarLanguage.text("选区已变化，请重新选择。", "The selection changed. Select the text again."))
                    }
                    if decision.action == .desktop || decision.action == .launch || !decision.requestedSources.isEmpty {
                        try await submitted.resumeReview(in:self,before:deadline)
                    }
                }
                try await applyDecision(decision, text:text, snapshot:bound)
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                guard entry?.detached == true || pendingCommandUnedited else { dialogue = nil; resumeParkedCommand(); return }
                if error is ModelKeyIssue, !hasVerifiedModelKey, entry?.detached != true {
                    trace?.fail()
                    dialogue = nil
                    showModelKeyPrompt = true
                    resumeParkedCommand()
                    return
                }
                let message: String
                if let failure = error as? CommandResolutionFailure {
                    switch failure {
                    case .choice:
                        message = settings.commandBarLanguage.text("模型没有选出可用的操作。按 → 恢复原话后重试，或直接补充要求。", "The model returned an invalid action. Press → to restore your request, or add details.")
                    case .parameters(let reason):
                        let language = settings.commandBarLanguage
                        switch reason {
                        case "action_delivery_conflict":
                            message = language.text("所选操作无法完成全部要求。按 → 恢复原话。", "The chosen action couldn’t cover all requested results. Press → to restore your request.")
                        case "missing_operation", "unavailable_operation":
                            message = language.text("未选中可用的工具。按 → 恢复原话。", "No available tool was selected. Press → to restore your request.")
                        case "unsupported_input", "blank_input":
                            message = language.text("工具无法使用这些初始内容。按 → 恢复原话。", "The tool couldn’t use the initial content. Press → to restore your request.")
                        case "new_copy_target":
                            message = language.text("新建和继续已有项目的指令冲突。按 → 恢复原话。", "The action conflicts with the selected project. Press → to restore your request.")
                        case "conflicting_edit_target":
                            message = language.text("修改目标不一致，未改动卡片。按 → 恢复原话。", "The edit targets conflicted. No cards changed. Press → to restore your request.")
                        case "missing_control_target", "unavailable_control", "invalid_control", "control_has_input":
                            message = language.text("没能确认要操作的对象和动作，未执行。按 → 恢复原话。", "I couldn’t confirm the target and action. Nothing ran. Press → to restore your request.")
                        case "missing_file_use":
                            message = language.text("模型未说明如何使用附件。文件已保留，按 → 恢复原话。", "The model left out how to use the attachments. Your files are saved. Press → to restore your request.")
                        default:
                            message = language.text("模型返回的操作参数不完整或无效，未执行。按 → 恢复原话后重试。", "The model returned invalid or missing action details. Nothing ran. Press → to restore your request.")
                        }
                    }
                } else if let failure = error as? PipelineFailure {
                    message = failure == .targetUnavailable
                        ? settings.commandBarLanguage.text("目标任务已变化，请重新选择。", "The task changed. Please select it again.")
                        : settings.commandBarLanguage.text("未能理解这条指令，请重试。", "I couldn't interpret this request. Please try again.")
                } else { message = error is AppError ? error.localizedDescription : friendlyFailure(error) }
                if let entry, entry.detached {
                    let owner = entry.owner ?? entry.id
                    let mid = recordSubmission(text,owner:owner,submission:entry)
                    rememberRetry(text,for:owner,source:mid)
                    trace?.fail(text: message)
                    deliverReply(message,kind:.failure,taskID:owner)
                } else { showCommandFailure(message) }
            }
        }
    }

    private func recordExchange(_ text: String, reply: String, choices: [DialogueChoice] = [], projectChoices: [Int:ProjectChoice]? = nil,
                                owner: UUID?, question: Bool, localReply: String? = nil, submission:BarSubmission? = nil) {
        let group = (submission?.turns ?? dialogueTurns).last?.clarificationID ?? UUID()
        let thread = messages.last(where: { $0.requestID == group })?.taskID ?? owner ?? submission?.id ?? UUID()
        appendMessage(text, isUser:true, taskID:thread, requestID:group)
        let replies = question ? questionChoices(choices) : []
        let mid = appendMessage(reply, isUser:false, taskID:thread, requestID:group, excludedFromRecall:localReply != nil,
                                replyChoices: question ? replies : nil, projectChoices:projectChoices)
        RequestTrace.current?.ready(reply: mid)
        if submission?.detached == true {
            if question { goalConversations.barQuestions[thread] = mid }
            unreadReplyIDs.insert(mid)
            return
        }
        dialogueTurns.append(.init(request:text, reply:localReply ?? reply, messageID:mid, clarificationID:question ? group : nil, choices:replies))
        dialogueTurns = GoalConversationMemory.bounded(dialogueTurns)
        command = ""
        dialogue = .exchange(reply, replies)
        commandFocusRequest += 1
    }

    @discardableResult
    func recordSubmission(_ text:String, owner:UUID, requestID:UUID? = nil,
                          localOnly:Bool = false, submission:BarSubmission? = nil) -> UUID {
        let group = (submission?.turns ?? dialogueTurns).last?.clarificationID
        var thread = owner
        if let group, let prior = messages.last(where: { $0.requestID == group })?.taskID, prior != owner {
            let reusable = canMaterializeConversation(prior)
            if reusable, sideTasks.contains(where: { $0.id == prior }) {
                // A native action may finish a question first raised by the agent.
                moveConversation(from:prior, to:owner)
                sideTasks.removeAll { $0.id == prior }
                taskActivityReceipts[prior] = nil
                if ambientRequestID == prior { ambientRequestID = nil }
                removeReminders { $0.owner == prior }
            } else if !reusable ||
                      messages.contains(where: { $0.taskID == prior && $0.requestID != group }) {
                thread = prior
            }
        }
        let id = appendMessage(text, isUser:true, taskID:thread, requestID:group ?? requestID,
                               excludedFromRecall:localOnly)
        if let group {
            associateMessages(requestID:requestID ?? group, messageID:id, taskID:thread)
        }
        return id
    }

    private func commitCommand(_ text: String, owner: UUID, restoreFocus: Bool = true,
                               awaitingContent: Bool = false, answersQuestion: Bool = true, submission:BarSubmission? = nil) -> UUID {
        if let submission, submission.detached {
            let message = recordSubmission(submission.text,owner:owner,submission:submission)
            if answersQuestion, let last = messages.last(where: { !$0.isUser && $0.taskID == owner }),
               reminders.contains(where: { $0.id == last.id && $0.needsInput }) { dismissReminder(last.id) }
            return message
        }
        voiceInput.cancel()
        if conversationTaskID == nil { predictionEngine.submitted(awaitingContent: awaitingContent) }
        backgroundRequest = true
        dismissFeedback()
        dialogueJob = nil
        let entered = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = recordSubmission(dialogueTurns.isEmpty || entered.isEmpty ? text : entered, owner:owner)
        if awaitingContent && commandSessionActive {
            selectionConsent = nil
            dialogue = .delivering(messageID: message)
            return message
        }
        command = ""
        if commandParked || (commandPanelVisible && (conversationTaskID == nil || !restoreFocus || conversationTaskID != owner)) {
            selectChat(false, restoreFocus: restoreFocus)
        } else { cancelDialogue() }
        if answersQuestion, let last = messages.last(where: { !$0.isUser && $0.taskID == owner }),
           reminders.contains(where: { $0.id == last.id && $0.needsInput }) { dismissReminder(last.id) }
        return message
    }

    func finishCommandDelivery(_ messageID: UUID, failure: String? = nil) {
        guard case .delivering(let pending) = dialogue, pending == messageID else { return }
        guard ownsCommandDelivery(messageID) else {
            dialogue = nil
            commandParked = false
            refreshCommandSuggestions()
            return
        }
        if let failure {
            showCommandFailure(failure, submitted: messageID)
            predictionEngine.endDialogue()
        } else {
            selectChat(false)
        }
    }

    private func submit(_ task: SourcedTask) {
        let origin = selectionOrigin
        if case .selection(let selection, _, let id) = task.source, task.inputs.count == 1 {
            if canShareSubmittedSelection {
                execute(task, material: selection)
            } else {
                dialogue = nil
                commandSuggestions = []
                pendingSource = PendingSource(selection: selection, selectionID: id) { [weak self] in
                    guard let self else { return }
                    self.execute(task, material: selection, once: self.selectionOrigin.map(self.selectionRecipients.contains) != true)
                }
                selectionConsent = SelectionConsent(origin: origin, count: selection.count, preview: String(selection.prefix(80)))
            }
            return
        }
        dialogue = .thinking
        commandActivity?.detail = settings.commandBarLanguage.text("正在读取材料", "Reading source")
        dialogueJob = RequestTrace.task(RequestTrace.current) { [self] in
            let values: [String:String]
            let start = ProcessInfo.processInfo.systemUptime
            do {
                values = try await DecisionLimit.run(seconds: 8) { [self] in
                    var readings = [String:String]()
                    var remaining = MaterialReadError.maxTextUnits
                    for source in task.inputs {
                        try Task.checkCancellation()
                        guard !source.requiresCapturePermission || predictionEngine.externalContextEnabled else { throw MaterialReadError.disabled }
                        let text = try await source.read()
                        remaining -= text.utf16.count
                        guard remaining >= 0 else { throw MaterialReadError.tooLarge }
                        readings[source.input.rawValue] = text
                    }
                    return readings
                }
                guard task.inputs.allSatisfy({ !$0.requiresCapturePermission || predictionEngine.externalContextEnabled }) else { throw MaterialReadError.disabled }
            } catch {
                guard !Task.isCancelled else { return }
                dialogueJob = nil
                let failure = error as? MaterialReadError ?? ((error as? URLError)?.code == .timedOut ? .timeout : .inaccessible)
                Diagnostics.record("source_read_failed", ["kind": task.source.input.rawValue, "reasonCode": failure.rawValue,
                    "seconds": ProcessInfo.processInfo.systemUptime - start])
                guard pendingCommandUnedited, selectionOrigin == origin else { dialogue = nil; resumeParkedCommand(); return }
                showCommandFailure(failure.message(settings.commandBarLanguage))
                return
            }
            guard !Task.isCancelled else { return }
            dialogueJob = nil
            guard pendingCommandUnedited, selectionOrigin == origin else {
                dialogue = nil
                resumeParkedCommand()
                refreshCommandSuggestions()
                return
            }
            guard let material = values[task.source.input.rawValue] else { showCommandFailure(PipelineFailure.targetUnavailable.localizedDescription); return }
            let selection = values[TaskInput.selection.rawValue]
            let needsSelectionConsent = selection != nil && !canShareSubmittedSelection
            if needsSelectionConsent || values.contains(where: { $0.key != TaskInput.selection.rawValue && !TaskMemory.safeContent($0.value) }) {
                dialogue = nil
                pendingSource = PendingSource(selection: selection, selectionID: task.inputs.compactMap(\.selectionID).first) { [weak model = self] in
                    model?.execute(task, material: material, once: true, values:values)
                }
                let preview = task.inputs.compactMap { values[$0.input.rawValue] }.joined(separator:"\n")
                selectionConsent = SelectionConsent(origin: origin, count: preview.count, preview: String(preview.prefix(80)))
                return
            }
            execute(task, material: material, values:values)
        }
    }

    private func execute(_ task: SourcedTask, material: String, once: Bool = false, values: [String:String]? = nil) {
        for id in task.inputs.compactMap(\.selectionID) where !predictionEngine.containsSelection(id) {
            showCommandFailure(settings.commandBarLanguage.text("选区已变化，请重新选择。", "The selection changed. Select the text again."))
            return
        }
        let supplied = SubmittedMaterial(values: values ?? [task.source.input.rawValue:material],recipient:selectionOrigin)
        switch task.output {
        case .agent(let intake):
            do {
                try intake.validate(in:self)
                guard task.inputs.allSatisfy({ !$0.requiresCapturePermission || predictionEngine.externalContextEnabled }) else {
                    throw AppError.message(MaterialReadError.disabled.message(settings.commandBarLanguage))
                }
                try deliverTask(task.request,intake:intake,material:supplied)
            } catch { showCommandFailure(error.localizedDescription) }
        case .text(let style):
            let id = UUID()
            let message = commitCommand(task.request, owner: id, awaitingContent: true)
            requestedLocations[id] = task.location
            let page: TaskSource.Page?
            if case .page(let original) = task.source { page = original } else { page = nil }
            let selectionKey: String?
            if case .selection(_, let key, _) = task.source { selectionKey = key } else { selectionKey = nil }
            readingRequests.begin(task.request, id: id, messageID: message, intent: style, input: task.source.input,
                                  selection: once ? material : nil, material: once ? nil : material, page: page,
                                  selectionKey: selectionKey)
        }
    }

    private func showExistingProject(_ target: UUID, text: String, owner: UUID?, submission: BarSubmission?) async {
        let thread = owner ?? target
        let submitted = commitCommand(text, owner:thread, restoreFocus:false, answersQuestion:false, submission:submission)
        let confirmed = (try? await revealProject(target)) != nil
        guard !Task.isCancelled, let entry = messages.last(where:{ $0.taskID == thread && $0.isUser }),
              entry.id == submitted else { return }
        let item = sideTasks.first(where:{ $0.id == target })
        let reply: String
        if !confirmed {
            reply = userText("未能确认项目已显示，请重试。", "Couldn’t confirm that the project opened. Please retry.")
        } else if let item, item.isRetainedCard {
            reply = userText("已打开「\(item.title)」。", "Opened “\(item.title)”.")
        } else {
            reply = userText("已显示任务记录，未执行新操作。", "Showing the task record. No new action was performed.")
        }
        let response = appendMessage(reply, isUser:false, taskID:thread, requestID:entry.requestID)
        if confirmed { RequestTrace.current?.ready(reply: response, cards: [target]) }
        if !confirmed && !commandSessionActive && command.isEmpty && messages.last(where:{ $0.isUser })?.id == submitted {
            selectChat(true, restoreFocus:false, conversation:owner)
            showCommandFailure(reply, submitted:submitted)
        }
    }

    private func applyDecision(_ proposed: CommandDecision, text: String, snapshot: CommandSnapshot) async throws {
        let submission = snapshot.submission
        var turns = submission?.turns ?? dialogueTurns
        let target = try snapshot.resolve(proposed, in: self)
        var decision = proposed
        if proposed.action == .control, proposed.operation == TaskControl.restart.rawValue,
           let target, let handle = proposed.target, snapshot.targets[handle]?.controlState?.phase == .paused {
            decision = progressQuestion(target,submission:proposed.submission)
        }
        // A question is a possible destination, not permission to move its exchange.
        // Only a selected reply or an explicit conversation keeps that question active.
        let conversation = decision.submission?.conversationDestination
        try conversation?.check(in:self)
        if let group = turns.last?.clarificationID {
            let selected = conversation?.task ?? snapshot.owner
            if selected == nil || !messages.contains(where: { $0.requestID == group && $0.taskID == selected }) {
                turns.removeAll { $0.clarificationID == group }
            }
        }
        // A historical turn can identify a conversation. Only its current question can supply choices.
        if let conversation, let last = messages.last(where: { $0.taskID == conversation.task }),
           last.replyChoices != nil, last.issueResolved != true, turns.last?.messageID != last.id,
           decision.submission?.history.contains(where: { $0.messageID == last.id && $0.clarificationID != nil }) == true {
            turns = pendingExchanges(for:conversation.task, endingAt:last)
            guard turns.last?.messageID == last.id else { throw PipelineFailure.targetUnavailable }
        }
        submission?.turns = turns
        if submission?.detached != true { dialogueTurns = turns }
        let thread = turns.last?.clarificationID
        let pending = turns.filter { thread != nil && $0.clarificationID == thread }
        let request = decision.action == .task && decision.submission != nil ? text : (pending.map(\.request) + [text]).joined(separator: "\n")
        let id = target ?? UUID()
        if decision.fileUse == .unavailable || (!snapshot.localFiles.isEmpty &&
            (decision.fileUse == .keep || decision.fileUse == .processText) && ![.clipboard, .task].contains(decision.action)) {
            let reason = decision.message?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
            let detail = !reason.isEmpty ? reason : userText("当前操作无法读取这些附件。", "This operation cannot read these attachments.")
            throw AppError.message(detail + userText("附件仍在本机，可调整要求后重试。", " Files remain local. Adjust the request and retry."))
        }
        switch decision.action {
        case .clipboard:
            do {
                try verifyCollection(decision, snapshot: snapshot, id: id)
                try Task.checkCancellation()
                guard try snapshot.resolve(decision, in: self) == target,
                      submission?.detached == true || pendingCommandUnedited else { throw PipelineFailure.targetUnavailable }
                let card = try prepareCollection(decision, request: request, snapshot: snapshot, id: id)
                _ = commitCommand(request, owner: id, submission:submission)
                publishCollection(card, request: request, location: decision.location)
                RequestTrace.current?.ready(cards: [card.id])
                recordToolDelivery(success: true, repaired: false)
            } catch is CancellationError { throw CancellationError() }
            catch {
                recordToolDelivery(success: false, repaired: false)
                throw error
            }
        case .ask, .answer:
            recordExchange(text, reply:decision.message!, choices:decision.action == .ask ? decision.options ?? [] : [],
                           projectChoices:decision.projectChoices,
                           owner:decision.submission?.conversationDestination?.task ?? target ?? snapshot.owner, question:decision.action == .ask, submission:submission)
        case .activity:
            let days = decision.days ?? 7
            guard let scope = decision.operation else { throw PipelineFailure.interpretation }
            let cutoff = Calendar.current.date(byAdding: .day, value: 1 - days, to: Calendar.current.startOfDay(for: Date())) ?? Date()
            let tasks = Dictionary((archivedTaskHistory + sideTasks).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            let items = taskHistoryItems.filter { item in
                guard item.updated >= cutoff, let task = tasks[item.id] else { return false }
                switch scope {
                case "reading": return task.reading != nil
                case "media": return task.isMediaTask || playbackTarget(task.id) != nil
                case "open": return item.state == "Open"
                default: return true
                }
            }
            let summary = "\(items.count) entries in the last \(days) days"
            let lines = items.map { item in
                let state = item.state
                return item.updated.formatted(date: .abbreviated, time: .shortened) + "  " + String(item.title.prefix(80)) + " · " + state
            }
            recordExchange(text, reply:([summary] + lines).joined(separator:"\n"), owner:snapshot.owner,
                           question:false, localReply:summary, submission:submission)
        case .desktop:
            let app = decision.application == "current" ? snapshot.application : decision.application
            guard let app, let action = DesktopOperation.Action(rawValue: decision.operation ?? "") else { throw PipelineFailure.targetUnavailable }
            if action.requiresTakeover && !computerUseEnabled {
                showCommandFailure("Computer Use (Experimental) is off. Enable it in Settings → Data → Features & Permissions.")
                return
            }
            let operation = try DesktopOperation.prepare(application: app, action: action, model: self, chinese: false, text: decision.message)
            try await requestDesktop(operation)
        case .launch:
            let appName = LaunchableApp.key(decision.application!)
            let matches = launchableApplications().filter { $0.names.contains(appName) || $0.bundleID.lowercased() == appName }
            guard matches.count == 1, let app = matches.first else {
                recordExchange(text, reply:"Which app? Please give its full name.", owner:snapshot.owner, question:true, submission:submission)
                return
            }
            try await requestDesktop(DesktopOperation(appName: app.name, action: .focus, chinese: false, launchRequest: text) { [weak self] in
                guard let self else { throw CancellationError() }
                #if DEBUG
                if let check = self.openApplicationCheck { try await check(app.url); return }
                #endif
                try await app.open()
            })
        case .reading:
            let input = decision.source!
            if input == .missing {
                let ask = settings.commandBarLanguage.text("贴一下原文或文件路径。", "Paste the text or file path here.")
                recordExchange(text, reply:ask, owner:snapshot.owner, question:true, submission:submission)
                return
            }
            if input == .inline {
                let message = commitCommand(request, owner: id, awaitingContent: true, submission:submission)
                requestedLocations[id] = decision.location
                readingRequests.begin(request, id: id, messageID: message, intent: decision.intent!, input: .inline)
                return
            }
            guard let source = snapshot.sources[input] else { throw PipelineFailure.targetUnavailable }
            submit(SourcedTask(request: request, source: source, output: .text(decision.intent!), location: decision.location))
        case .upgradeCardModel:
            guard let target, let key = decision.target, let selection = snapshot.targets[key]?.cardModel,
                  selection.canUpgrade else { throw PipelineFailure.targetUnavailable }
            try setCardModel(.sol, in: target, expecting: selection)
            let reply = userText("这张卡从下次运行起使用 Sol。点卡片底部的 Sol 可以换回 Luna。",
                                 "This card will use Sol on future runs. To switch back, open the model menu at the bottom of the card and choose Luna.")
            recordExchange(text, reply: reply, owner: target, question: false, submission:submission)
        case .readingLayout, .followUp:
            guard let target, let index = sideTasks.firstIndex(where: { $0.id == target }),
                  var reading = sideTasks[index].reading else { throw PipelineFailure.targetUnavailable }
            let message = commitCommand(request, owner: target, submission:submission)
            if decision.action == .followUp {
                readingRequests.submit(request, id: target, messageID: message)
            } else {
                if let i = messages.lastIndex(where: { $0.id == message }) { messages[i].excludedFromRecall = true }
                if let copy = decision.copy { reading.copyButton = copy }
                if let size = decision.fontSize { reading.fontSize = size }
                if decision.remember == true {
                    if let copy = decision.copy { preferences.set(copy, forKey: "reading.copy." + reading.intent.rawValue) }
                    if let size = decision.fontSize { preferences.set(size, forKey: "reading.font." + reading.intent.rawValue) }
                }
                sideTasks[index].reading = reading
                commitTaskChanges()
                recordTaskEvent(target, "reading layout updated")
                RequestTrace.current?.ready(cards: [target])
            }
            if detachedIDs.contains(target) { floatingWindows.focus(target) }
            else { selectTask(target, expanded: true) }
        case .recoverPlayback, .control:
            guard let target else { throw PipelineFailure.targetUnavailable }
            if decision.action == .recoverPlayback {
                guard recoverPlayback(target, trace: RequestTrace.current) else { throw PipelineFailure.targetUnavailable }
                _ = commitCommand(request, owner: target, answersQuestion: false, submission:submission)
            } else {
                guard let operation = decision.operation else { throw PipelineFailure.interpretation }
                guard let action = TaskControl(rawValue:operation) else { throw PipelineFailure.interpretation }
                try applyControl(action, to: target, at: snapshot.receivedAt, trace: RequestTrace.current)
                _ = commitCommand(request, owner:target, answersQuestion:false, submission:submission)
            }
        case .show:
            guard let target else { throw PipelineFailure.targetUnavailable }
            await showExistingProject(target,text:text,owner:snapshot.owner,submission:submission)
        case .timer:
            guard let seconds = decision.seconds else { throw PipelineFailure.interpretation }
            var task = try SideTask.countdown(seconds: seconds, title: decision.title ?? "Timer", receivedAt: snapshot.receivedAt)
            task.intent = request
            if listedTasks.contains(where: { $0.kind == .timer && $0.timerSubject == task.timerSubject }) {
                let base = task.timerSubject
                let names = Set(listedTasks.map(\.timerSubject))
                var number = 2
                while names.contains("\(base) #\(number)") { number += 1 }
                task.title = "\(base) #\(number)"
            }
            let goal = decision.submission?.id ?? UUID(), attempt = UUID()
            work.begin(goalID:goal,runID:attempt,request:text)
            let token = try work.reserveEffect(runID:attempt,operation:"timer_start",newViews:[task.id],wholeGoal:true)
            _ = commitCommand(request, owner: task.id, submission:submission)
            requestedLocations[task.id] = decision.location
            installCountdown(task, fromCommand: true)
            presentNewTask(task.id, request: request)
            if let view = work.view(task.id), (try? work.confirmDelivery(of:[view])) != nil {
                for result in view.artifacts { work.link(result,to:goal) }
                work.settleEffect(runID:attempt,token:token,state:.verified)
                work.finish(goalID:goal,runID:attempt,status:.completed,taskID:task.id)
                RequestTrace.current?.ready(cards: [task.id])
            } else {
                work.settleEffect(runID:attempt,token:token,state:.unconfirmed)
                work.finish(goalID:goal,runID:attempt,status:.waiting,taskID:task.id)
            }
        case .everyday:
            guard let card = InstalledProject.local(decision.operation,in:preferences) else { throw PipelineFailure.interpretation }
            let fresh = UUID()
            _ = commitCommand(request, owner: fresh, submission:submission)
            requestedLocations[fresh] = decision.location
            defer { requestedLocations[fresh] = nil }
            do {
                try await openInstalledCopy(card, request: request, id: fresh, content: decision.message,
                                            items: decision.items, receivedAt: snapshot.receivedAt)
                RequestTrace.current?.ready(cards: [fresh])
            }
            catch {
                deliverReply(error.localizedDescription, kind: .failure, taskID: fresh)
            }
        case .settings, .expand, .collapse, .hide:
            _ = commitCommand(text, owner: id, submission:submission)
            switch decision.action {
            case .settings: onSettings?()
            case .expand: reveal()
            case .collapse: collapse()
            default: hide()
            }
            RequestTrace.current?.ready()
        case .forget:
            guard let target, target == snapshot.owner, let handle = decision.memoryHandle, memoryChoices(for: target)[handle] != nil else {
                throw PipelineFailure.targetUnavailable
            }
            let message = commitCommand(text, owner: target, submission:submission)
            if handleForgetRequest(text, task: target, messageID: message, handle: handle) {
                RequestTrace.current?.ready(reply: messages.last?.id)
            }
        case .siteReport:
            _ = commitCommand(text, owner: id, submission:submission)
            if !handleSiteReport(text, owner: id, reference: target, siteURL: decision.siteURL) {
                deliverReply("Specify the website.", kind: .needsInput, taskID: id)
            } else { RequestTrace.current?.ready(reply: messages.last?.id) }
        case .groupEdit:
            let message = commitCommand(request, owner: UUID(), submission:submission)
            startCommand(request, receivedAt: snapshot.receivedAt, messageID: message, conversationReference: snapshot.owner, submission:decision.submission, resolveGroup: true)
        case .codex: throw CodexCommand.disabled
        case .task:
            let fresh = snapshot.forced || decision.newInstance == true
            let destination = fresh ? nil : target
            let intake = try TaskIntake(decision,snapshot:snapshot,destination:destination,model:self)
            if let input = decision.source, let source = snapshot.sources[input] {
                submit(SourcedTask(request: request, source: source, output: .agent(intake),
                                   location: decision.location))
                return
            }
            try deliverTask(request,intake:intake,material:nil)
        }
    }

    private func deliverTask(_ request: String, intake: TaskIntake, material: SubmittedMaterial?) throws {
        let snapshot = intake.snapshot
        let decision = intake.decision
        let destination = intake.destination
        let fresh = snapshot.forced || decision.newInstance == true
        if let destination, !sideTasks.contains(where: { $0.id == destination }),
           !restoreHistoryTask(destination, showCard: false) { throw PipelineFailure.targetUnavailable }
        let conversation = decision.submission?.conversationDestination
        try conversation?.check(in:self)
        let thread = conversation?.task ?? destination ?? snapshot.submission?.fileOwner ?? UUID()
        let expectsAnswer = decision.submission?.deliveries?.contains { $0.evidence == .answer } == true
        let message = commitCommand(request, owner: thread,
                                    awaitingContent: decision.action == .task && (destination == nil || expectsAnswer), submission:snapshot.submission)
        if let index = messages.lastIndex(where: { $0.id == message }) {
            messages[index].localFileSource = snapshot.attachmentSource
            messages[index].acceptanceCriteria = decision.criteria
            if intake.usesFiles {
                messages[index].localFileIDs = snapshot.localFiles.map(\.id)
                messages[index].processTextFiles = decision.fileUse == .processText
            }
        }
        if let destination {
            let bound = PreparedRequest(text: request, intent: RequestIntent(kind: .general, includeOriginal: decision.includeOriginal, targetTaskID: destination.uuidString),
                triage: nil, model: self, explicitSelection: true)
            submitTaskRequest(request, taskID: destination, messageID: message, prepared: bound, sourceMaterial: material,
                              goal:decision.submission, initialCall:decision.initialCall)
        } else {
            startCommand(request, receivedAt: snapshot.receivedAt, messageID: message, forceNewTask: fresh || material != nil,
                conversationReference: snapshot.owner, requestedLocation: decision.location, sourceMaterial: material, submission:decision.submission, initialCall:decision.initialCall)
        }
    }

    func startCommand(
        _ text: String, taskID submittedTaskID: UUID? = nil, receivedAt: Date? = nil, messageID: UUID? = nil,
        prepared: PreparedRequest? = nil, forceNewTask: Bool = false, conversationReference: UUID? = nil, requestedLocation: TaskLocation? = nil,
        sourceMaterial: SubmittedMaterial? = nil, activityTitle: String? = nil, submission: GoalSubmission? = nil, initialCall: ModelProposal? = nil, resolveGroup: Bool = false
    ) {
        let taskID = submittedTaskID
        var started = false
        defer {
            if !started { RequestTrace.current?.fail() }
            if !started, let messageID {
                finishCommandDelivery(messageID, failure: userText("未能启动任务，请检查模型连接。", "Couldn’t start the task. Check the model connection."))
            }
        }
        if let prepared, prepared.target != nil, !prepared.usable(text: text, explicit: taskID, model: self) {
            agent.replyKind = .needsInput
            deliverReply(userText("原来的任务已变化，请重新选择。", "The original task changed. Please select it again."),
                         kind: .needsInput, taskID: messageID.flatMap { mid in messages.first { $0.id == mid }?.taskID })
            return
        }
        guard canSubmitWithModel() else {
            if let messageID, !ownsCommandDelivery(messageID), commandSessionActive { return }
            if commandSessionActive && (!command.isEmpty || composerMarked || voiceInput.active) { return }
            selectChat(true, conversation: taskID)
            if messageID == nil && command.isEmpty { command = text }
            return
        }
        if let taskID, !restoreHistoryTask(taskID, showCard: false) {
            deliverReply(PipelineFailure.targetUnavailable.localizedDescription, kind: .failure, taskID: taskID)
            return
        }
        guard settings.main.isConfigured else {
            deliverReply(
                "Connect a model in Settings to start.", kind: .authorization,
                taskID: messageID.flatMap { mid in messages.first(where: { $0.id == mid })?.taskID })
            return
        }
        if let goal = submission, let saved = goal.resume, work.resumable(goal.id)?.id != saved.id {
            if let messageID, !ownsCommandDelivery(messageID), let owner = messages.first(where:{ $0.id == messageID })?.taskID {
                deliverReply(PipelineFailure.targetUnavailable.localizedDescription, kind:.failure,taskID:owner)
            } else { showCommandFailure(PipelineFailure.targetUnavailable.localizedDescription) }
            return
        }
        let run = RequestRun(model:self, forceNewTask:forceNewTask, submission:submission)
        run.initialCall = initialCall
        run.trace = RequestTrace.current?.handoff()
        started = true
        work.begin(goalID: run.goalID, runID: run.runID, request: text)
        run.needsGroupScope = resolveGroup
        run.conversationReference = conversationReference
        run.requestedLocation = requestedLocation
        run.sourceMaterial = sourceMaterial
        run.activityTitle = activityTitle ?? messageID.flatMap { id in messages.last { $0.id == id }?.text }
        run.receivedAt = receivedAt ?? messageID.flatMap { id in messages.first { $0.id == id }?.date } ?? Date()
        #if DEBUG
            run.agent.interpretationOverride = agent.interpretationOverride
            run.agent.placementCompletionOverride = agent.placementCompletionOverride
            run.agent.completionOverride = agent.completionOverride
        #endif
        commandRuns.append(run)
        RequestRun.$current.withValue(run) {
            launchCommand(text, taskID: taskID, messageID: messageID, prepared: prepared, run: run)
        }
    }

    // Advance waiting edits only across this run's verified commit to the same artifact.
    // A later, unrelated program replacement must still fail the version check.
    func advanceQueuedEdits(after run: RequestRun) {
        for index in queuedTaskRequests.indices {
            let next = queuedTaskRequests[index]
            guard let id = next.queuedEdit, run.verifiedCardEdits.contains(next.taskID),
                  work.view(next.taskID)?.selected == id,
                  let proof = run.agent.executionLedger.fulfilled.values.compactMap(\.artifact).first(where: { $0.artifact == id }),
                  work.completionRevision(for:id,since:proof.revision) != nil else { continue }
            queuedTaskRequests[index].goal?.deliveries?[0].binding = proof
        }
    }

    private func launchCommand(_ text: String, taskID: UUID?, messageID: UUID?, prepared: PreparedRequest?, run: RequestRun) {
        adaptive.invalidate()
        adaptive.blockedSources.remove(taskID ?? browser.id)
        latestIntent = text
        taskFailed = false
        agent.operatedPage = false
        refreshHover()
        agentStopping = false
        activity = "On it…"
        beginAmbientRequest(text, taskID: taskID, messageID: messageID)
        if let workspaceID = run.codexWorkspaceID, let index = sideTasks.firstIndex(where: { $0.id == (taskID ?? requestCardID) }) {
            sideTasks[index].codexWorkspaceID = workspaceID
        }
        agentTask = Task {
            defer {
                run.trace?.finish(run)
                run.sourceMaterial = nil
                if taskFailed, let page = requestPageID { adaptive.suspendAutomaticUpdates(page) }
                let owner = activeRequest?.replyTaskID ?? activeRequest?.owner?.id ?? activeRequest?.placeholderID
                if let messageID = run.submittedDraft?.id ?? messageID {
                    let failure = run.completion.goal == .partial
                        ? messages.last(where: { !$0.isUser && $0.taskID == owner })?.text
                            ?? userText("任务未完成，请重试。", "The task didn’t finish. Try again.")
                        : nil
                    if failure != nil, let owner, let message = run.submittedDraft ?? messages.first(where: { $0.id == messageID }) {
                        rememberRetry(message.text, for: owner)
                    }
                    finishCommandDelivery(messageID, failure: failure)
                }
                let status = finishAmbientRequest()
                if status == .completed { advanceQueuedEdits(after:run) }
                if status == .completed || status == .partial {
                    recordToolDelivery(success: status == .completed, repaired: run.agent.acceptanceRejected)
                }
                work.finish(goalID: run.goalID, runID: run.runID, status: status, taskID: owner,
                            waitingFor: run.completion.activity == .needsInput ? run.pendingQuestionID : nil)
                if browserRun === run { browserRun = nil }
                commandRuns.removeAll { $0 === run }
                if commandRuns.isEmpty { idleRun = run; taskRanking.schedule() }
                refreshHover()
                run.activity = ""
                agentStopping = false
                agentTask = nil
                if !messagesAfterStop.isEmpty {
                    let next = messagesAfterStop.joined(separator: "\n")
                    messagesAfterStop.removeAll()
                    latestIntent = next
                    taskFailed = false
                    RequestTrace.$current.withValue(nil) { DecisionLimit.$budget.withValue(nil) { startCommand(next) } }
                } else if let index = queuedTaskRequests.firstIndex(where: { runOwning($0.taskID) == nil }) {
                    var next = queuedTaskRequests.remove(at: index)
                    if let id = next.queuedEdit, let previous = next.prepared,
                       let output = next.goal?.deliveries?.first, let expected = output.binding,
                       expected.artifact == id, work.view(next.taskID)?.selected == id,
                       output.canBind(id,revision:expected.revision,in:work) {
                        next.prepared = PreparedRequest(text:next.text,intent:previous.intent,triage:previous.triage,
                                                        model:self,explicitSelection:true)
                    }
                    RequestTrace.$current.withValue(next.trace) {
                        DecisionLimit.$budget.withValue(nil) {
                            startCommand(
                                next.text, taskID: next.isNewTask ? nil : next.taskID, receivedAt: next.receivedAt,
                                messageID: next.messageID, prepared: next.prepared, sourceMaterial: next.sourceMaterial, submission:next.goal)
                        }
                    }
                } else if agent.operatedPage && !taskFailed {
                    adaptive.changed()
                }
            }
            do {
                try run.bindSubmission(messages.first(where: { $0.id == messageID }))
                if let checking = connectionCheckTask {
                    await checking.value
                    try Task.checkCancellation()
                }
                let budget=DecisionLimit.budget ?? DecisionLimit.Budget()
                run.repairBudget=budget
                let reply = try await DecisionLimit.$budget.withValue(budget) {
                    try await agent.run(text, receivedAt: requestReceivedAt, taskID: taskID, prepared: prepared)
                }
                try Task.checkCancellation()
                if agent.acceptanceIssue != nil { throw PipelineFailure.execution }
                if !run.failed && !run.awaitingPresentation && (agent.replyKind == .success || agent.replyKind == .information) {
                    do {
                        if !reply.isEmpty, run.acceptedCodexDirectory == nil, !run.isStaged(reply) {
                            try agent.prepareDelivery(reply, run: run)
                        }
                        try run.finishAttachments(reply:reply)
                    }
                    catch { agent.acceptanceIssue = error.localizedDescription; throw error }
                }
                if !reply.isEmpty { deliverReply(reply, kind: agent.replyKind, verification:agent.lastToolVerification) }
            } catch is EffectUnconfirmed {
                guard !Task.isCancelled else { return }
                agent.replyKind = .unconfirmed
                deliverReply(userText("操作结果尚未确认，未重复执行。", "The result is unconfirmed. The operation was not repeated."), kind: .unconfirmed)
            } catch is CancellationError { taskFailed = true } catch {
                taskFailed = true
                if !Task.isCancelled {
                    if agent.acceptanceIssue != nil {
                        let issue = friendlyFailure(error)
                        agent.replyKind = .failure
                        failAmbientRequest(issue)
                        deliverReply(issue, kind: .failure)
                    } else if error is ModelAccessError && agent.retainedReading == nil {
                        agent.replyKind = .authorization
                        reportModelAccessIssue(error)
                    } else {
                        if let reading = agent.retainedReading {
                            let reason = (error as? TaskBlocker)?.reason
                            let message = reading + "\n" + (reason ?? userText("已保留核实的读数。其余部分未完成。", "Verified reading saved. The rest of the request is incomplete."))
                            if let snapshot = agent.retainedSnapshot,
                                let id = requestCardID ?? activeRequest?.owner?.id, id == agent.activeTaskID,
                                sideTasks.contains(where: { $0.id == id && $0.kind == .result }) {
                                publishTaskSurface(snapshot, id: id)
                                if let i = sideTasks.firstIndex(where: { $0.id == id }) {
                                    sideTasks[i].interfaceIssue = reason ?? userText("已保存快照。其余操作未完成。", "Snapshot saved. Further actions are incomplete.")
                                }
                                Diagnostics.record("verified_snapshot_retained", ["taskID": id.uuidString])
                            }
                            agent.replyKind = .failure
                            deliverReply(message, kind: .failure)
                        } else {
                            var message = friendlyFailure(error)
                            let done = agent.executionLedger.fulfilled.count
                            let total = agent.executionLedger.deliveries.count
                            if done > 0 && done < total {
                                message = userText("已核实完成 \(done)/\(total) 项。","Verified \(done) of \(total) requested results. ") + message
                            }
                            agent.replyKind = .failure
                            failAmbientRequest(message)
                            deliverReply(message, kind: .failure)
                        }
                    }
                }
            }
        }
    }
    func cancel() {
        guard busy else { return }
        agentStopping = true
        messagesAfterStop.removeAll()
        agent.stop()
        agentTask?.cancel()
        activity = "Stopping…"
    }
}
