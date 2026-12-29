import Foundation

struct PreparedAction {
    let gestureID = UUID()
    let tool: AgentToolName
    let arguments: [String: Any]
    let goal: Int?
    let revision: Int
    let request: RequestExecutionLedger
    let method: (version: String, kind: SideTaskKind)?
    var programVersions: Set<String> = []
    var additionalGoals: [Int] = []
    var readback: ServiceReadback?
    var reviewedRead: OperationReview.NextRead?
    var amendingCardPatch = false
}

@MainActor
extension AgentController {
    func invalidatePendingInterface(_ name: String) {
        if nativeRequestActive && ["compose_ui", "reuse_ui"].contains(name) {
            interfaceAttempted = true
            pendingSurface = nil
        }
    }

    func execute(_ name: String, _ input: [String: Any], goal proposedGoal: Int? = nil, requestScoped: Bool = true)
        async throws -> [String: Any]
    {
        let action = try prepareAction(name, input, goal: proposedGoal)
        return try await execute(action, requestScoped: requestScoped)
    }

    func prepareAction(_ name: String, _ input: [String: Any], goal: Int? = nil) throws -> PreparedAction {
        try Task.checkCancellation()
        let tool = try AgentToolRegistry.resolve(name)
        try authorizeTool(tool)
        var payload = input
        let rawGoal = payload.removeValue(forKey:"goal")
        if let rawGoal, !(rawGoal is NSNull) {
            guard let index = rawGoal as? Int, index >= 0,
                  (try? ToolContract.validate(rawGoal, schema:DeliveryGoal.indexSchema, path:"$.goal")) != nil else {
                throw ToolArgumentError(path:"$.goal",issue:"Use a nonnegative integer index from the current deliveries.",reasonCode:"invalid_goal_index")
            }
        }
        let additional = payload.removeValue(forKey:"additionalGoals")
        if let additional, !(additional is NSNull) {
            try ToolContract.validate(additional,schema:DeliveryGoal.additionalSchema,path:"$.additionalGoals")
            guard additional is [Int] else {
                throw ToolArgumentError(path:"$.additionalGoals",issue:"Use indexes from the current deliveries.")
            }
        }
        do {
            var versions = Set<String>()
            var arguments = try programs.resolve(name, ToolContract.arguments(name, payload), library:model.work) { versions.insert($0) }
            try authorizeTool(tool, arguments:arguments)
            let readback = try ServiceReadback(tool,arguments:&arguments,agent:self)
            let recipe = tool == .reuseSavedUi
                ? try model.interfaceMemory.recipe(arguments["id"] as? String ?? "") : nil
            return PreparedAction(tool: tool, arguments: arguments, goal: goal ?? rawGoal as? Int,
                                  revision: steeringRevision, request: executionLedger,
                                  method: recipe.map { (SavedMethod.digest($0), $0.kind) },
                                  programVersions:versions, additionalGoals:additional as? [Int] ?? [],readback:readback)
        } catch {
            invalidatePendingInterface(name)
            throw error
        }
    }

    func execute(_ action: PreparedAction, requestScoped: Bool = true, moreStepsInBatch: Bool = false, timeLeft:TimeInterval? = nil) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard action.request === executionLedger, action.revision == steeringRevision else { throw CancellationError() }
        let name = action.tool.rawValue
        let arguments = action.arguments
        try authorizeTool(action.tool, arguments:arguments)
        try model.work.requirePrograms(action.programVersions)
        if nativeRequestActive { try bindExecutionRequirements(name, arguments) }
        let ledger = requestScoped ? executionLedger : RequestExecutionLedger()
        let nested = ToolExecutionScope.current != nil
        let resolved = try HostOperation.resolve(action.tool,arguments:arguments,agent:self)
        let mutation = resolved.writes
        let identity = resolved.identity(action.readback?.original ?? arguments,gestureID:action.gestureID)
        // A revision of the explicitly bound version has one delivery index.
        // Keep it through verification, including when restoring an earlier
        // program. verifyDestination below checks the actual object and version.
        let single = ledger.deliveries.count == 1 ? ledger.deliveries.first : nil
        let boundEdit = action.tool == .presentUi && mutation && arguments["preview"] as? Bool != true &&
            (arguments["patch"] as? Bool == true || arguments["appEdit"] != nil || arguments["restorePrevious"] as? Bool == true) &&
            single?.evidence == .project && single?.operation == nil && single?.binding != nil
        let implicit = !nested && single != nil && ledger.fulfilled.isEmpty &&
            (boundEdit || (action.tool.declaresCompletion(arguments) && (mutation || (single?.binding == nil && single?.operation == nil))))
        // A plain final message is converted to finish(answer). Bind it only
        // when the declared answer is the sole outstanding result.
        let finalAnswer = !nested && action.tool == .finish && arguments["outcome"] as? String == "answer" &&
            ledger.fulfilled.count + 1 == ledger.deliveries.count
            ? ledger.deliveries.indices.first { ledger.deliveries[$0].evidence == .answer && ledger.fulfilled[$0] == nil } : nil
        let requestedGoal = nested && action.goal == nil ? nil : try ledger.resolveGoal(action.goal ?? finalAnswer ?? (implicit ? 0 : nil))
        // Validate any supplied index, but a question or status report never delivers
        // a project. The completion tool checks the actual receipts before closing.
        let reporting = action.tool == .finish && ["needs_input","blocked","verified"].contains(arguments["outcome"] as? String ?? "")
        let goal = reporting ? nil : requestedGoal
        if !action.additionalGoals.isEmpty {
            guard !nested, mutation, let goal, ledger.deliveries.indices.contains(goal) else {
                throw ToolArgumentError(path:"$.additionalGoals",issue:"Bind the primary requested output first.")
            }
            var assigned = Set([goal])
            for index in action.additionalGoals {
                guard ledger.deliveries.indices.contains(index), ledger.fulfilled[index] == nil,
                      !ledger.uncertainGoals.contains(index), assigned.insert(index).inserted else {
                    throw ToolArgumentError(path:"$.additionalGoals",issue:"Select distinct outstanding results.")
                }
            }
        }
        let indexes = (goal.map { [$0] } ?? []) + action.additionalGoals
        if !nested && ledger.deliveries.count > 1 && mutation && goal == nil && action.tool.declaresCompletion(arguments) {
            throw ToolArgumentError(path: "$.goal", issue: "Assign this action to one of the declared goals.", reasonCode:"goal_required")
        }
        if let goal, ledger.deliveries[goal].evidence == .answer,
           ledger.fulfilled.count < ledger.deliveries.count - 1 {
            throw ToolArgumentError(path:"$.goal", issue:"Deliver the conversational answer last, after verifying the other results.", reasonCode:"answer_pending")
        }
        let ticket = steeringRevision
        let signature = RequestExecutionLedger.signature(name, identity, goal: goal)
        if mutation, let step = arguments["stepID"] as? String, let previous = ledger.logicalSteps[step], previous != signature {
            throw ToolArgumentError(path:"$.stepID",issue:"This ID belongs to a different operation. Inspect its receipt before choosing a separate step.")
        }
        func publish(_ receipt: RequestExecutionLedger.Receipt) throws -> [String: Any] {
            if let wanted = action.readback?.signature, wanted != receipt.readbackSignature {
                throw ToolArgumentError(path:"$.readback",issue:"This submission already ran with different verification. Inspect its receipt or use a separate read. No new request was sent.")
            }
            if ticket == steeringRevision && requestScoped && !nested { lastToolVerification = receipt.verification }
            return receipt.result
        }
        if mutation, goal == nil, ledger.fulfilled.contains(where: { index, receipt in
            receipt.signature == RequestExecutionLedger.signature(name, identity, goal:index)
        }) {
            throw ToolArgumentError(path:"$.goal",issue:"This operation is already verified. Use the pending goal index only for a separate requested action.",reasonCode:"already_verified")
        }
        if mutation, let goal, let receipt = ledger.fulfilled[goal] {
            guard receipt.signature == signature else {
                throw ToolArgumentError(path:"$.goal", issue:"This goal was already delivered by a different operation. Keep its receipt.",reasonCode:"goal_already_delivered")
            }
            Diagnostics.record("effect_reused", ["name": name, "goal": goal, "revision": ticket])
            return try publish(receipt)
        }
        if mutation, let entry = ledger.entries[signature] {
            switch entry {
            case .running(let work): return try publish(await work.value)
            case .succeeded(let receipt):
                Diagnostics.record("effect_reused", ["name": name, "revision": ticket])
                return try publish(receipt)
            }
        }
        let output = goal.map { ledger.deliveries[$0] }
        let outputs = indexes.map { ledger.deliveries[$0] }
        for item in outputs {
            if let operation = item.operation, arguments["action"] as? String != operation && arguments["operation"] as? String != operation {
                throw ToolArgumentError(path:"$.goal",issue:"No action ran. Choose the registered operation declared for this goal. Leave preparatory steps unnumbered.",reasonCode:"operation_mismatch")
            }
            if let binding = item.binding { try verifyDestination(binding,for:action,in:ledger) }
        }
        if mutation, (action.tool == .httpRequest || action.tool == .callTool), !outputs.isEmpty,
           (action.readback == nil || outputs.count != 1 || output?.evidence != .effect) {
            throw ToolArgumentError(path:"$.goal",issue:"Only an independently checked service effect can deliver this goal. Declare readback or leave a preparatory submission unnumbered. No operation ran.")
        }
        let existing: Set<UUID> = outputs.contains(where:{ $0.target == "new" }) ? Set(model.work.snapshot.artifacts.keys) : []
        let resultScope: RequestExecutionLedger.EffectScope = {
            if action.tool == .calendarEvents { return .capability(.calendarCreate) }
            if action.tool.capability.domain == .native { return .capability(action.tool) }
            guard name == "operate_result", let raw = arguments["result"] as? String,
                  let id = UUID(uuidString:raw), let target = model.work.artifact(id), target.native == nil,
                  let action = arguments["action"] as? String,
                  let operation = target.definition.actions.first(where:{ $0.id == action }),
                  [.code, .runtime, .remote].contains(operation.kind) else { return .unrestricted }
            return .result(id)
        }()
        if mutation && ledger.conflicts(with:resultScope) {
            throw EffectUnconfirmed()
        }
        if mutation, let goal, ledger.uncertainGoals.contains(goal) {
            throw EffectUnconfirmed()
        }
        invalidatePendingInterface(name)
        let scope = ToolExecutionContext()
        scope.amendingCardPatch = action.amendingCardPatch
        scope.reviewedRead = action.reviewedRead
        scope.deliveryTarget = outputs.compactMap(\.binding).first
        scope.deliveryEvidence = output?.evidence
        scope.fileGoals = outputs.filter { $0.evidence == .file }
        let signals = outputs.compactMap(\.signals)
        if !signals.isEmpty { scope.requiredSignals = Set(signals.joined()) }
        scope.requiredInteractions = Set(outputs.flatMap { $0.interactions ?? [] })
        scope.requiredClipboard = Set(outputs.compactMap(\.clipboard))
        scope.requiredOutputClipboard = Set(outputs.compactMap(\.outputClipboard))
        scope.programVersions = action.programVersions
        if mutation { scope.edit = focusedEdit }
        scope.closesGoal = !nested && !moreStepsInBatch && action.tool.declaresCompletion(arguments)
            && (!ledger.hasGoals || ledger.complete || (goal != nil && ledger.fulfilled.count + action.additionalGoals.count == ledger.deliveries.count - 1))
        if mutation && !nested { ledger.latestVerifiedStep = nil }
        let owner = RequestRun.current
        let durable:UUID?
        if mutation, let owner, model.work.snapshot.attempts[owner.runID] != nil {
            durable = try model.work.reserveEffect(runID:owner.runID, operation:name)
        } else { durable = nil }
        if let durable, let owner {
            scope.bindNewViews = { [work = model.work, runID = owner.runID] ids in
                try work.bindNewViews(ids,runID:runID,token:durable)
            }
        }
        let reservation = mutation ? ledger.reserve(resultScope) : nil
        if mutation, let step = arguments["stepID"] as? String { ledger.logicalSteps[step] = signature }
        let expires = timeLeft.map { ContinuousClock.now + .seconds($0) }
        let operation = Task { @MainActor in
            do {
                let result = try await ToolExecutionScope.$current.withValue(scope) {
                    try Task.checkCancellation()
                    guard ticket == self.steeringRevision else { throw CancellationError() }
                    try self.authorizeTool(action.tool, arguments:arguments)
                    guard try HostOperation.resolve(action.tool,arguments:arguments,agent:self) == resolved else {
                        throw PipelineFailure.targetUnavailable
                    }
                    #if DEBUG
                    try ToolExecutionContext.beforeExecutionCheck?(name)
                    #endif
                    defer { scope.edit = nil }
                    let value:[String:Any]
                    if let readback = action.readback {
                        value = try await readback.run(action,agent:self) { try await self.dispatch(action) }
                    } else { value = try await self.dispatch(action) }
                    #if DEBUG
                    if mutation && scope.effectStarted { try await ToolExecutionContext.afterIssuedCheck?() }
                    #endif
                    return value
                }
                try Task.checkCancellation()
                if let expires, ContinuousClock.now >= expires { throw ExplorationLimit() }
                guard action.request === self.executionLedger, ticket == self.steeringRevision else { throw CancellationError() }
                if scope.notApplied, !scope.effectStarted, scope.verification == nil, scope.readBackViews.isEmpty {
                    if let durable, let owner {
                        self.model.work.settleEffect(runID:owner.runID,token:durable,state:.notApplied)
                    }
                    if let reservation { ledger.settle(reservation, uncertain: false) }
                    ledger.entries.removeValue(forKey: signature)
                    if let step = arguments["stepID"] as? String { ledger.logicalSteps.removeValue(forKey:step) }
                    return RequestExecutionLedger.Receipt(result: result, verification: nil)
                }
                let readBack = scope.readBackViews.isEmpty ? nil : ToolVerification(reply:self.model.userText("已保存。","Saved."))
                let proof = scope.verification ?? readBack
                if output != nil, mutation, scope.effectStarted, proof == nil { throw EffectUnconfirmed() }
                // A write-capable tool can also preview or reject an operation without applying it.
                // Pending and uncertain effects already block completion while they are unresolved.
                if mutation && !nested && (scope.effectStarted || proof != nil || !scope.outcomes.isEmpty) {
                    ledger.invalidateCompletion()
                }
                if !nested && action.tool != .finish, let proof, !proof.needsInput { ledger.latestVerifiedStep = proof }
                let receipt = RequestExecutionLedger.Receipt(result:result,verification:goal == nil ? scope.verification : proof,
                                                             signature:signature,readbackSignature:action.readback?.signature)
                if !["develop", "run_python", "run_command"].contains(name), let run = RequestRun.current { self.model.work.record(runID: run.runID, operation: name) }
                let priorCount = ledger.fulfilled.count
                if !indexes.isEmpty {
                    ledger.record(receipt,for:indexes,outcomes:scope.outcomes,existing:existing)
                }
                if let reservation {
                    if let durable, let owner {
                        let verified = scope.verification?.needsInput == false || !scope.readBackViews.isEmpty
                        let capture = verified && !nested && requestScoped && self.focusedEdit == nil &&
                            owner.submission != nil && owner.localFiles.isEmpty && owner.sourceMaterial == nil && ledger.fulfilled.count > priorCount
                        let saved = capture ? ledger.checkpoint(in:self.model.work,token:durable) : nil
                        self.model.work.settleEffect(runID:owner.runID,token:durable,state:verified ? .verified : .returned,checkpoint:saved)
                    }
                    ledger.settle(reservation, uncertain: false)
                    ledger.entries[signature] = .succeeded(receipt)
                }
                let draftRead = action.tool == .controlTask && arguments["draft"] != nil
                if requestScoped, !draftRead, self.recovery.observed(action.tool, signature: signature, result: result, proof: scope.verification, facts:scope.observations) {
                    DecisionLimit.budget?.advance()
                    owner?.submission?.continuation.advance()
                }
                Diagnostics.record(
                    "effect_receipt",
                    [
                        "name": name, "goal": goal ?? -1,
                        "requestID": self.model.activeRequest?.id.uuidString ?? "",
                        "seconds": Date().timeIntervalSince(self.requestStartedAt),
                        "verified": scope.verification != nil, "closingRequested": scope.closesGoal, "revision": ticket,
                    ])
                return receipt
            } catch {
                if let reservation {
                    if let durable, let owner {
                        self.model.work.settleEffect(runID:owner.runID,token:durable,state:scope.effectStarted && !(error is ConfirmedOperationFailure) ? .unconfirmed : .notApplied)
                    }
                    ledger.settle(reservation, uncertain: scope.effectStarted && !(error is ConfirmedOperationFailure))
                    if scope.effectStarted, !(error is ConfirmedOperationFailure) { ledger.uncertainGoals.formUnion(indexes) }
                    ledger.entries.removeValue(forKey: signature)
                    if !scope.effectStarted || error is ConfirmedOperationFailure, let step = arguments["stepID"] as? String {
                        ledger.logicalSteps.removeValue(forKey:step)
                    }
                }
                if reservation != nil, scope.effectStarted,
                   !(error is ConfirmedOperationFailure) {
                    Diagnostics.record("effect_unconfirmed", ["name": name, "category": Diagnostics.category(error),
                        "requestID": self.model.activeRequest?.id.uuidString ?? "", "revision": ticket])
                    throw EffectUnconfirmed()
                }
                throw ToolArgumentError.decoding(error) ?? error
            }
        }
        let watchdog = expires.map { deadline in
            Task { @MainActor in
                do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
                operation.cancel()
            }
        }
        defer { watchdog?.cancel() }
        if mutation { ledger.entries[signature] = .running(operation) }
        let work = Task { @MainActor in
            try await withTaskCancellationHandler(
                operation: {
                    try await operation.value.result
                }, onCancel: { operation.cancel() })
        }
        // Keep the outer task as the cancellation root. Each await propagates cancellation to its child.
        if !nested { executionTask = work }
        defer { if !nested && ticket == steeringRevision { executionTask = nil } }
        do {
            _ = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        } catch is CancellationError where !Task.isCancelled && expires.map({ ContinuousClock.now >= $0 }) == true {
            throw ExplorationLimit()
        }
        return try publish(await operation.value)
    }

    func unavailableReason(_ name:String) -> String {
        guard let tool = AgentToolName(rawValue:name) else { return "Unknown host capability." }
        do { try authorizeTool(tool) } catch { return error.localizedDescription }
        switch tool {
        case .runPython, .runCommand: return "No compatible isolated local runtime is available."
        case .publishFiles: return "Run and verify the files in this request first."
        case .controlTask, .manageTask: return "Select an existing project in this request first."
        case .controlMedia: return "Choose a page with a controllable media session."
        default: return "The current host or target does not expose this operation."
        }
    }

    private func authorizeTool(_ tool: AgentToolName, arguments: [String:Any]? = nil) throws {
        let name = tool.rawValue
        if tool == .handoffCodex && !model.codexHandoffEnabled { throw CodexCommand.disabled }
        if tool == .screenshot && !canReviewPage {
            throw AppError.message("The current task needs its own WebKit page and a vision-enabled model. Use observe for page contents.")
        }
        if tool == .previewCard && requestConnection?.endpoint.vision != true {
            throw AppError.message("This model cannot inspect images. Continue with the card definition and interaction checks.")
        }
        guard permitsFocusedEditTool(tool, arguments:arguments) else {
            throw AppError.message("This operation is outside the selected project's edit scope. Use a read-only input or modify the bound project.")
        }
        if nativeRequestActive && unavailableTools.contains(name) {
            throw AppError.message("This path is unavailable for the current request. Use the suggested fallback.")
        }
        if [.human, .humanInstruction].contains(tool.capability.access), !nativeRequestActive {
            throw AppError.message("Native actions require an active human request.")
        }
        if tool.capability.access == .humanInstruction, !hasHumanInstruction {
            throw PipelineFailure.interpretation
        }
    }

    private func dispatch(_ prepared: PreparedAction) async throws -> [String: Any] {
        try Task.checkCancellation()
        let tool = prepared.tool
        let name = tool.rawValue
        let input = prepared.arguments
        let revision = prepared.revision
        guard prepared.request === executionLedger, revision == steeringRevision else { throw CancellationError() }
        try model.work.requirePrograms(prepared.programVersions)
        let policy = tool.capability
        if nativeRequestActive { model.transitionRequest(to: tool == .finish ? .verifying : policy.publishesInterface ? .presenting : .executing) }
        if nativeRequestActive {
            let action = tool == .controlMedia ? "media" : (input["action"] as? String ?? name)
            let operation = input["operation"] as? String ?? ""
            if requestIntent.needsBrowserContext && model.hasMedia && requestIntent.playbackIntent != "play",
                name == "navigate" || ["reload", "back", "forward"].contains(action)
                    || (action == "media" && ["seek", "next", "previous"].contains(operation)),
                requestIntent.mediaSetting == "loop" || requestIntent.mediaSetting == "unloop"
            {
                throw AppError.message(
                    "Loop settings must not navigate, reload, seek or restart playback. Use the media loop operation, or report that it is unavailable."
                )
            }
        }
        let needsPage = policy.preparesPage || prepared.method?.kind == .web || (tool == .finish && completionNeedsPage(input))
        if policy.domain == .browser || needsPage && model.requestPageID != nil {
            try await model.acquireBrowserForCommand()
        }
        if needsPage, let owner = model.requestPageID {
            try await model.prepareTaskSource(owner)
            preparedBrowser = true
        }
        try Task.checkCancellation()
        guard prepared.request === executionLedger, revision == steeringRevision else { throw CancellationError() }
        try authorizeTool(tool, arguments:input)
        if let binding = ToolExecutionScope.current?.deliveryTarget {
            try verifyDestination(binding, for:prepared, in:executionLedger)
        }
        if let version = prepared.method?.version {
            guard try model.interfaceMemory.version(input["id"] as? String ?? "") == version else {
                throw PipelineFailure.targetUnavailable
            }
        }
        if tool == .controlMedia {
            return try await executeMediaControl(input)
        }
        switch policy.domain {
        case .data: return try await executeDataTool(name, input, revision: revision)
        case .workspace: return try await executeWorkspaceTool(name, input, revision: revision)
        case .native: return try await executeNativeTool(name, input, revision: revision)
        case .browser: return try await executeBrowserTool(name, input, revision: revision)
        case .completion: return try await executeCompletionTool(name, input, revision: revision)
        }
    }

}
