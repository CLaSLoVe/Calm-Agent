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
        // Only edits that keep current private inputs can cross a data-only save.
        // Invocations and snapshot restores still need the original revision.
        let restores = arguments["restorePrevious"] as? Bool == true
        let preservesValues = restores
            ? presentationDestination().flatMap { view in
                model.work.design(item.id)?.previousLocalVersion?.preservesPrivateSaves(in:view, from:item)
              } == true
            : arguments["appEdit"] != nil || arguments["app"] != nil
        guard tool == .presentUi, item.definition.privateState == true,
              preservesValues,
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

    func verifyPublishedFiles(_ files:[PublishedFile], in view:UUID) throws {
        guard let task = model.sideTasks.first(where: { $0.id == view }) else { throw PipelineFailure.targetUnavailable }
        if let document = task.workFile {
            guard files.count == 1, let file = files.first,
                  document.directoryID == file.id, document.name == file.name, document.version == file.version
            else { throw EffectUnconfirmed() }
            try document.verifyContents()
            return
        }
        guard task.isFileCollection, let saved = try model.attachmentStore.load()[view] else { throw EffectUnconfirmed() }
        let current = model.attachments(for:view)
        for file in files {
            guard let item = current.first(where:{ $0.id == file.id }),
                  item.name == file.name, item.version == file.version, item.produced == true,
                  saved.contains(item) else { throw EffectUnconfirmed() }
            try file.version.check(model.attachmentURL(item))
        }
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
        for (view, files) in publishedFiles {
            try verifyPublishedFiles(files,in:view)
            verifiedFiles.formUnion(files.map(\.outcome))
        }
        // Check the exact file, including restored checkpoints and runtime exports.
        for receipt in executionLedger.fulfilled.values {
            guard let outcome = receipt.outcome, case .file(let id,let name) = outcome,
                  !verifiedFiles.contains(outcome) else { continue }
            if let file = executionLedger.folderFiles[id] {
                guard file.name == name, (try? file.verify()) != nil else { throw EffectUnconfirmed() }
                continue
            }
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
