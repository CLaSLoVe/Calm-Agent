import Foundation

@MainActor
extension AgentController {
    func verifyDestination(_ binding: DeliveryGoal.Binding, for action: PreparedAction, in ledger: RequestExecutionLedger) throws {
        try verifyDestination(binding, tool:action.tool, arguments:action.arguments, in:ledger)
    }

    func verifyDestination(_ binding: DeliveryGoal.Binding, tool:AgentToolName, arguments:[String:Any], in ledger:RequestExecutionLedger) throws {
        let explicit = (arguments["result"] as? String).flatMap(UUID.init(uuidString:))
        let destination = tool == .presentUi
            ? presentationDestination().flatMap { model.work.view($0)?.selected }
            : explicit ?? model.work.view(activeTaskID)?.selected
        guard try HostOperation.resolve(tool,arguments:arguments,agent:self).writes, destination == binding.artifact,
              let item = model.work.artifact(binding.artifact) else {
            throw ToolArgumentError(path:"$.goal", issue:"No action ran. Use the declared project with a tool that updates that project.", reasonCode:"project_mismatch")
        }
        let expected = ledger.currentRevision(binding)
        guard item.revision != expected else { return }
        // A program edit restores the live private values at commit. An invocation or a
        // restore can depend on the exact previous state and must keep its original lock.
        guard tool == .presentUi, item.definition.privateState == true,
              arguments["appEdit"] != nil || arguments["app"] != nil,
              arguments["restorePrevious"] as? Bool != true,
              model.work.completionRevision(for:item.id,since:expected) != nil else {
            throw ToolArgumentError(path:"$.goal", issue:"No action ran. The bound project version changed. Do not replay this edit or select another project. Report the conflict without a delivery index.",reasonCode:"project_version_changed")
        }
    }

    // Use the same receipts for an implicit finish and a lost final decision.
    // Never infer completion of a remote action or an outstanding answer.
    var verifiedLocalDelivery: ToolVerification? {
        let ledger = executionLedger
        guard replyKind == .success, acceptanceIssue == nil,
              !requestIntent.requiresFreshData || freshSourceLoaded,
              RequestRun.current?.awaitingPresentation == false,
              ledger.complete,
              let proof = ledger.verificationForFinish, !proof.needsInput else { return nil }
        for (index, goal) in ledger.deliveries.enumerated() {
            guard let receipt = ledger.fulfilled[index] else { return nil }
            switch goal.evidence {
            case .project: guard receipt.artifact != nil else { return nil }
            case .file: guard case .file = receipt.outcome else { return nil }
            default: return nil
            }
        }
        return proof
    }

    func prepareDelivery(_ reply: String, run: RequestRun) throws {
        guard run.submission != nil else { return }
        try Task.checkCancellation()
        guard run.agent === self, !run.stopping else { throw CancellationError() }
        if executionLedger.awaitingReceipt || !executionLedger.uncertainGoals.isEmpty { throw EffectUnconfirmed() }
        guard !run.awaitingPresentation, executionLedger.complete else {
            throw ToolArgumentError(path: "$.delivery", issue: "A requested step or presentation is outstanding. Keep the verified work and finish the remaining steps.")
        }
        if let saved = run.submission?.resume { try saved.validate(in:model.work) }
        for receipt in executionLedger.fulfilled.values {
            guard let binding = receipt.artifact else { continue }
            let revision = executionLedger.currentRevision(binding)
            let current = model.work.artifact(binding.artifact)
            let privateEdit = run.verifiedCardEdits.contains { model.work.view($0)?.selected == binding.artifact }
                && current?.definition.privateState == true
                && model.work.completionRevision(for:binding.artifact,since:revision) != nil
            guard current?.revision == revision || privateEdit else {
                throw ToolArgumentError(path:"$.delivery",issue:"A delivered project changed after verification. Inspect the current version without replaying earlier writes.")
            }
        }
        if replyKind == .information {
            try run.submission?.conversationDestination?.check(in: model)
            guard run.localFiles.isEmpty || run.ownsLocalReply(reply) else {
                throw ToolArgumentError(path: "$.delivery", issue: "Bind the actual submitted files to the local worker and return its answer via replyKey.")
            }
        }
        var verifiedFiles = Set<RequestExecutionLedger.Outcome>()
        for (id, names) in publishedFiles {
            guard let task = model.sideTasks.first(where: { $0.id == id }) else { throw PipelineFailure.targetUnavailable }
            for name in names {
                if let file = task.workFile, file.name == name {
                    try file.verifyContents()
                    verifiedFiles.insert(.file(file.directoryID,name:name))
                } else {
                    guard let file = model.attachments(for: id).first(where: { $0.name == name }) else {
                        throw PipelineFailure.targetUnavailable
                    }
                    guard let version = file.version else { throw EffectUnconfirmed() }
                    try version.check(model.attachmentURL(file))
                    verifiedFiles.insert(.file(file.id,name:name))
                }
            }
        }
        // Check the exact file, including restored checkpoints and runtime exports.
        for receipt in executionLedger.fulfilled.values {
            guard let outcome = receipt.outcome, case .file(let id,let name) = outcome,
                  !verifiedFiles.contains(outcome) else { continue }
            guard let file = model.work.snapshot.artifacts.values.compactMap(\.file)
                .first(where:{ $0.directoryID == id && $0.name == name }) else { throw EffectUnconfirmed() }
            try file.verifyContents()
        }
        let views = try run.publishedViewIDs.map { id in
            guard let view = model.work.view(id) else { throw EffectUnconfirmed() }
            return view
        }
        if !views.isEmpty { try model.work.confirmDelivery(of: views) }
        run.stageDelivery(reply)
    }
}
