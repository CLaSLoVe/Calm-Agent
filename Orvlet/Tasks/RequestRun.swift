import Foundation

@MainActor
final class RequestRun {
    @TaskLocal static var current: RequestRun?
    unowned let model: AppModel
    let goalID: UUID
    var trace: RequestTrace?
    private(set) var submission: GoalSubmission?
    var strategyExchanges: [DialogueTurn] = []
    func reviseGoal(_ text:String) {
        guard var goal = submission else { return }
        for id in agent.publishedFiles.keys {
            guard let file = model.sideTasks.first(where: { $0.id == id })?.workFile else { continue }
            goal.earlierDocuments["document-" + file.directoryID.uuidString] = DeliveredDocument(view: id, directory: file.directoryID)
        }
        goal.continuation.revise()
        repairBudget?.advance()
        goal.supersededRequests.append(goal.request)
        goal.request = text
        goal.uncheckedLinks = []
        goal.deliveries = nil
        goal.resume = nil
        submission = goal
        model.work.revise(goalID,request:text,revision:goal.continuation.revision)
        awaitingPresentation = false
        streamText = ""
        publishedViewIDs.removeAll()
        verifiedCardEdits.removeAll()
        localReply=nil
        initialCall=nil
        delivery = nil
        answerReferences = nil
    }
    var repairBudget:DecisionLimit.Budget?
    var initialCall: ModelProposal?
    let runID = UUID()
    private(set) var resultIDs: [UUID] = []
    private(set) var publishedViewIDs = Set<UUID>()
    private(set) var awaitingPresentation = false
    func retainResult(_ id: UUID, needsView: Bool = false) {
        if !resultIDs.contains(id) { resultIDs.append(id) }
        model.work.link(id,to:goalID)
        if needsView { awaitingPresentation = true }
    }
    func confirmPresentation(_ views: [WorkView]) throws {
        if submission != nil {
            try model.work.confirmDelivery(of: views)
            ToolExecutionScope.current?.readBackViews.append(contentsOf: views.map(\.id))
        }
        publishedViewIDs.formUnion(views.map(\.id))
        markPresented(views.flatMap(\.artifacts))
    }

    // A later export can change the request owner. Keep the initial window
    // on the new project in the delivery plan, independent of execution order.
    func initialProjectView(excluding previous: Set<UUID>) -> UUID? {
        let ledger = agent.executionLedger
        guard publishedViewIDs.count > 1, ledger.complete else { return nil }
        for (index, goal) in ledger.deliveries.enumerated() where goal.evidence == .project && goal.target == "new" {
            guard let proof = ledger.fulfilled[index], case .project(let artifact, _) = proof.outcome,
                  let raw = proof.result["task_id"] as? String, let id = UUID(uuidString: raw),
                  publishedViewIDs.contains(id), !previous.contains(id),
                  let view = model.work.view(id), view.closed != true, !view.hidden,
                  view.artifacts.contains(artifact) else { continue }
            return id
        }
        return nil
    }

    func markPresented(_ ids: [UUID]) {
        for id in ids { retainResult(id, needsView: false) }
        awaitingPresentation = false
    }
    lazy var agent = AgentController(model: model)
    var context: TaskRequestContext?
    var acceptedCodexDirectory: String?
    var choice: (id:UUID,continuation:CheckedContinuation<Bool,Never>)?
    var strategyPause = false
    private(set) var stoppedByChoice = false
    func stopByChoice() { stoppedByChoice = true; stopping = true }
    var codexWorkspaceID: UUID?
    var requestedLocation: TaskLocation?
    var answerReferences: [DocumentReference]?
    var sourceMaterial: SubmittedMaterial?
    var needsGroupScope = false
    var editingCards = Set<UUID>()
    // Presentation feedback only. A successful answer or operating a control
    // on an existing card does not mean its design was updated.
    var verifiedCardEdits = Set<UUID>()
    func isEditingCard(_ id: UUID) -> Bool {
        if editingCards.contains(id) || verifiedCardEdits.contains(id) { return true }
        guard owns(id), initialResources.contains(id), let selected = model.work.view(id)?.selected else { return false }
        let goals = agent.executionLedger.declared ? agent.executionLedger.deliveries : submission?.deliveries ?? []
        return goals.contains { $0.evidence == .project && $0.operation == nil && $0.binding?.artifact == selected }
    }
    var conversationReference: UUID?
    var attachments: [String: String] = [:]
    var localProject: (message:UUID, artifact:UUID, key:String, files:[UUID])?
    var localReply: (message: UUID, files: [UUID], text: String)?
    func ownsLocalReply(_ text: String) -> Bool {
        guard let receipt = localReply else { return false }
        return receipt.message == submittedDraft?.id && receipt.files == localFiles.map(\.id) && receipt.text == text
    }
    var submittedDraft: ChatMessage?
    var pendingQuestionID: UUID?
    var localFiles: [LocalAttachment] = []
    var acceptanceCriteria: [String] = []
    let forceNewTask: Bool
    let initialCandidates: Set<UUID>
    let initialResources: Set<UUID>
    var ambientID: UUID?
    var receivedAt = Date()
    var intent = ""
    var activityTitle: String?
    var reviewDetail: String?
    var streamText = ""
    var activity = ""
    var preparationLabel: String {
        switch activity {
        case "Reading page…": return "Reading…"
        case "Opening page…": return "Opening…"
        case "Building controls…": return "Preparing view…"
        case "Stopping…": return "Stopping…"
        default: return "Preparing…"
        }
    }
    var observingIssuedEffect = false
    private struct Delivery {
        let receipt: GoalReceipt
        let reply: String
        let references: [DocumentReference]
        var message: UUID?
    }
    private var delivery: Delivery?

    func stageDelivery(_ reply: String) {
        delivery = Delivery(receipt: GoalReceipt(goal: goalID, attempt: runID, revision: agent.steeringRevision), reply: reply, references: answerReferences ?? [])
    }

    func isStaged(_ reply: String) -> Bool {
        receipt(for: reply) != nil
    }

    func receipt(for reply: String) -> GoalReceipt? {
        guard let delivery, delivery.receipt.revision == agent.steeringRevision, delivery.reply == reply else { return nil }
        return delivery.receipt
    }

    func acknowledge(_ message: UUID, reply: String) {
        guard isStaged(reply), delivery?.message == nil else { return }
        delivery?.message = message
        if !delivered { delivery?.message = nil }
    }

    private var delivered: Bool {
        guard let delivery, let id = delivery.message,
              let saved = model.messages.first(where: { $0.id == id && !$0.isUser }),
              saved.receipt == delivery.receipt, isStaged(saved.text) else { return false }
        return delivery.references.allSatisfy { ref in
            (saved.references ?? []).contains { $0.url == ref.url && $0.excerpt == ref.excerpt && $0.observationID == ref.observationID }
        }
    }
    var failed = false
    var stopping = false
    var completion: (goal: WorkGoal.Status, activity: TaskActivity?, draftStatus: String) {
        if stoppedByChoice || stopping || Task.isCancelled { return (.stopped, .stopped, "Stopped") }
        if acceptedCodexDirectory != nil { return (.delegated, nil, "Handed to Codex") }
        if agent.replyKind == .authorization { return (.waiting, nil, "Waiting for model") }
        if observingIssuedEffect || agent.replyKind == .unconfirmed { return (.waiting, nil, "Unconfirmed") }
        if failed || agent.replyKind == .failure { return (.partial, .failed, "Needs attention") }
        if agent.replyKind == .needsInput { return (.waiting, .needsInput, "Waiting for reply") }
        if awaitingPresentation { return (.partial, .interfaceFailed, "View not updated") }
        if submission != nil && !delivered { return (.waiting, nil, "Awaiting delivery") }
        return (.completed, .succeeded, "Done")
    }
    var job: Task<Void, Never>?
    init(model: AppModel, forceNewTask: Bool = false, submission: GoalSubmission? = nil) {
        self.submission = submission
        self.goalID = submission?.id ?? UUID()
        self.model = model
        self.forceNewTask = forceNewTask
        initialResources = Set((model.sideTasks + model.archivedTaskHistory).map(\.id))
        initialCandidates = forceNewTask ? [] : Set((model.sideTasks + model.archivedTaskHistory).map(\.id))
    }
    func owns(_ id: UUID) -> Bool {
        context?.owner?.id == id || context?.placeholderID == id || editingCards.contains(id)
    }
}

extension AppModel {
    func runOwning(_ id: UUID) -> RequestRun? { commandRuns.first { $0.owns(id) } }

    var currentRun: RequestRun {
        if let run = RequestRun.current, run.model === self { return run }
        if let id = conversationTaskID, let run = runOwning(id) { return run }
        return commandRuns.last ?? idleRun
    }

    func stopCommand(for id: UUID) {
        if let run = runOwning(id) {
            guard run !== RequestRun.current else { return }
            RequestRun.$current.withValue(run) { cancel() }
        } else if RequestRun.current == nil, commandRuns.isEmpty && ownsRequest(id) { cancel() }
    }

    func acquireBrowserForCommand() async throws {
        guard let run = RequestRun.current, commandRuns.contains(where: { $0 === run }) else { return }
        if let owner = browserRun, owner !== run { activity = "Waiting for the browser…" }
        while let owner = browserRun, owner !== run {
            try await Task.sleep(for: .milliseconds(80))
        }
        try Task.checkCancellation()
        browserRun = run
    }
}

@MainActor
extension AppModel {
    func strategyDecision(_ run:RequestRun, question:String, accept:String) async -> Bool {
        guard let pending = run.submittedDraft, run.choice == nil, !Task.isCancelled else { return false }
        if dialogue == nil, !commandPanelVisible, command.isEmpty, commandRuns.count == 1 {
            selectChat(true,restoreFocus:false)
            dialogue = .delivering(messageID:pending.id)
        }
        guard ownsCommandDelivery(pending.id) else { return false }
        command = ""
        let token = UUID()
        let options = [DialogueChoice(title:accept,detail:userText("保留已完成的步骤。","Keep the verified steps."),decision:token),
                       DialogueChoice(title:userText("先停","Stop here"),detail:userText("保留当前结果。","Keep the current results."),decision:token)]
        run.strategyPause = true
        let mid = appendMessage(question,isUser:false,taskID:pending.taskID,requestID:run.context?.id)
        dialogueTurns.append(.init(request:pending.text,reply:question,messageID:mid,clarificationID:mid,choices:options))
        dialogueTurns = GoalConversationMemory.bounded(dialogueTurns)
        dialogue = .exchange(question,options)
        return await withTaskCancellationHandler(operation:{
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning:false) }
                else { run.choice = (token,continuation) }
            }
        },onCancel:{ Task { @MainActor in self.resolveStrategyChoice(token,accept:false) } })
    }

    func reviseSuspendedGoal(_ token:UUID, text:String) -> Bool {
        guard let run=commandRuns.first(where:{$0.choice?.id==token}),
              let waiting=run.choice, run.submission != nil, let draft=run.submittedDraft,
              let owner=draft.taskID, let request=run.context,
              conversationTaskID == nil || conversationTaskID==owner,
              !run.observingIssuedEffect, !run.stopping,
              Set(attachments(for:conversationTaskID).map(\.id)).isSubset(of:Set(draft.localFileIDs ?? []))
        else { return false }
        run.trace?.fail()
        run.trace = requestObserver?.send(command.isEmpty ? text : command)
        let id=appendMessage(text,isUser:true,taskID:owner,requestID:request.id)
        guard let index=messages.firstIndex(where:{$0.id==id}) else { return false }
        messages[index].localFileSource=draft.localFileSource
        messages[index].localFileIDs=draft.localFileIDs
        messages[index].processTextFiles=draft.processTextFiles
        run.submittedDraft=messages[index]
        run.acceptanceCriteria=[]
        run.context?.messageID=id
        run.activityTitle=text
        if let turn = dialogueTurns.last, turn.choices.first?.decision == token {
            run.strategyExchanges = GoalConversationMemory.bounded(run.strategyExchanges + [turn])
        }
        run.choice=nil; run.strategyPause=false
        command=""
        dialogue = .delivering(messageID:id)
        RequestRun.$current.withValue(run) { run.agent.steer(text) }
        Diagnostics.record("choice_superseded",["revision":run.agent.steeringRevision])
        waiting.continuation.resume(returning:false)
        return true
    }

    func resolveStrategyChoice(_ token:UUID, accept:Bool) {
        guard let run = commandRuns.first(where:{ $0.choice?.id == token }), let choice = run.choice else { return }
        run.choice = nil
        if dialogue?.choices.first?.decision == token, let draft = run.submittedDraft {
            if accept { dialogue = .delivering(messageID:draft.id) }
            else {
                let prior = dialogueTurns.last?.reply ?? ""
                dialogue = .exchange(prior + "\n" + userText("已停止。","Stopped."),[])
            }
        }
        if !accept { run.stopByChoice() }
        run.strategyPause = !accept
        choice.continuation.resume(returning:accept)
    }
}
