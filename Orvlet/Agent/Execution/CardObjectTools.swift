import WebKit

// Handles are request-local capabilities for one observation of one live
// object. They do not contain selector paths, filenames, pixels or text.
@MainActor struct ObservedCardObject {
    static let fields: [String:Set<String>] = [
        "replace":["text"], "transform":["code"], "select":["start","end"],
        "setRegion":["x","y","width","height"], "undo":[], "redo":[]
    ]
    let binding: CardObjects.Binding
    let request: UUID
    let steering: Int
    let slot: Int
    let version: Int
    let actions: [String]
}

@MainActor extension AgentController {
    private func objectRequest(for view:UUID) -> UUID? {
        guard hasHumanInstruction, ProgramAuthority.context == nil, let context = model.activeRequest,
              context.submittedTaskID == view, focusedEditID == nil || focusedEditID == view,
              requestIntent.targetTaskID == nil || requestIntent.targetTaskID.flatMap(UUID.init(uuidString:)) == view
        else { return nil }
        return context.id
    }

    func inspectCardObjects(_ input:[String:Any]) async throws -> [String:Any] {
        guard let raw = input["objectsFor"] as? String, let id = UUID(uuidString:raw),
              input["valuesFor"] == nil, input["offset"] == nil, let request = objectRequest(for:id) else {
            throw ToolArgumentError(path:"$.objectsFor",issue:"Use only the current request's exact open card view.")
        }
        let bindings = model.projectMounts.allObjects.compactMap { mount -> CardObjects.Binding? in
            guard mount.id == id, let web = mount.view as? CardObjectView else { return nil }
            return web.objects.binding()
        }
        guard bindings.count == 1, let binding = bindings.first, let web = binding.bridge?.web else {
            return ["view":raw,"objects":[],"status":"notMounted"]
        }
        let ledger = executionLedger, steering = steeringRevision
        let rows = try await web.callAsyncJavaScript("return cardObjects.inspect()",arguments:[:],
            in:nil,contentWorld:CardObjects.world) as? [[String:Any]] ?? []
        try Task.checkCancellation()
        guard ledger === executionLedger, steering == steeringRevision, binding.current(),
              objectRequest(for:id) == request else { throw CancellationError() }
        ToolExecutionScope.current?.observe(rows)
        ledger.cardObjects.removeAll()
        let objects = rows.compactMap { row -> [String:Any]? in
            guard let slot = row["slot"] as? Int, let version = row["version"] as? Int,
                  let actions = row["actions"] as? [String] else { return nil }
            let handle = UUID().uuidString
            ledger.cardObjects[handle] = ObservedCardObject(binding:binding,request:request,steering:steering,
                                                           slot:slot,version:version,actions:actions)
            var details = row
            details["slot"] = nil
            details["object"] = handle
            return details
        }
        return ["view":raw,"result":binding.result.uuidString,"revision":binding.revision,"objects":objects]
    }

    func operateCardObject(_ input:[String:Any]) async throws -> [String:Any] {
        func conflict() -> [String:Any] {
            ToolExecutionScope.current?.notApplied = true
            return ToolConflict.observation("objectChanged",["availableActions":["inspect_results"]])
        }
        let ledger = executionLedger
        guard let handle = input["object"] as? String, let target = ledger.cardObjects[handle],
              target.steering == steeringRevision, target.binding.current(),
              objectRequest(for:target.binding.view) == target.request,
              let web = target.binding.bridge?.web else { return conflict() }
        let binding = target.binding
        let fields = input["fields"] as? [String:String] ?? [:]
        guard let result = input["result"] as? String, UUID(uuidString:result) == binding.result,
              input["view"] == nil || (input["view"] as? String).flatMap(UUID.init(uuidString:)) == binding.view,
              input["resolution"] == nil, let action = input["action"] as? String,
              target.actions.contains(action), ObservedCardObject.fields[action] == Set(fields.keys),
              fields.values.allSatisfy({ $0.utf8.count <= CardProgram.storageBudget }) else {
            throw ToolArgumentError(path:"$.object",issue:"Use the inspected view, result, object, action and its exact fields.")
        }
        try Task.checkCancellation()
        ledger.cardObjects[handle] = nil
        let scope = ToolExecutionScope.current
        guard scope?.requiredClipboard.isEmpty != false, scope?.requiredOutputClipboard.isEmpty != false,
              scope?.requiredInteractions.isEmpty != false, scope?.requiredSignals?.isEmpty != false,
              scope?.fileGoals.isEmpty != false else {
            throw ToolArgumentError(path:"$.goal",issue:"A live object edit verifies the local change only. It cannot deliver a file or prove an app feature.")
        }
        let current = {
            binding.current() && self.executionLedger === ledger && self.steeringRevision == target.steering &&
                self.objectRequest(for:binding.view) == target.request
        }
        let review = OperationReview("Project",impact:.boundLocal,target:binding.view.uuidString,operation:action,
            payload:try JSONEncoder().encode(fields),version:"\(binding.result)/\(binding.revision)/\(target.slot)/\(target.version)")
        try await review.authorize(model,alert:{
            OperationReview.preview(model,title:model.userText("允许修改当前选区？","Allow editing the current selection?"),
                detail:model.work.artifact(binding.result)?.title ?? "Ferrila",contents:action+"\n"+JSONText.encode(fields))
        },current:current)
        var patch = fields
        if let code = fields["code"] {
            guard let text = try await web.callAsyncJavaScript("return cardObjects.selection(slot,version)",
                    arguments:["slot":target.slot,"version":target.version],in:nil,contentWorld:CardObjects.world) as? String,
                  !text.isEmpty, current() else { return conflict() }
            do {
                let output = try await model.taskCode.transform(code:code,text:text)
                guard output.utf8.count <= CardProgram.storageBudget else { throw PipelineFailure.execution }
                patch = ["text":output]
            } catch is CancellationError { throw CancellationError() }
            catch {
                // A worker exception may quote private input. Return only the contract.
                throw ToolArgumentError(path:"$.fields.code",issue:"The local transform must read input.text and return nonempty state.text.")
            }
        }
        try Task.checkCancellation()
        guard current() else { return conflict() }
        scope?.effectStarted = true
        let value = try await web.callAsyncJavaScript("return cardObjects.apply(slot,version,action,fields)",
            arguments:["slot":target.slot,"version":target.version,"action":action == "transform" ? "replace" : action,"fields":patch],
            in:nil,contentWorld:CardObjects.world)
        guard let applied = value as? [String:Any] else {
            scope?.effectStarted = false
            return conflict()
        }
        guard let version = applied["version"] as? Int, version != target.version,
              let rows = try await web.callAsyncJavaScript("return cardObjects.inspect()",arguments:[:],
                  in:nil,contentWorld:CardObjects.world) as? [[String:Any]],
              let now = rows.first(where: { $0["slot"] as? Int == target.slot }), now["version"] as? Int == version,
              executionLedger === ledger, steeringRevision == target.steering, objectRequest(for:binding.view) == target.request,
              binding.current(allowNewRevision:true), let artifact = model.work.artifact(binding.result)
        else { throw EffectUnconfirmed() }
        if let edit = scope?.edit, edit.id == binding.view, let actual = ProjectEdit.version(edit.id,in:model.work.snapshot) {
            edit.performed(actual)
        }
        ledger.observedRevisions[artifact.id] = artifact.revision
        RequestRun.current?.retainResult(artifact.id,needsView:false)
        let reply = model.userText("已更新「\(artifact.title)」中的选区。","Updated the selection in \(artifact.title).")
        // A live selection has a document version, but changing it need not
        // produce a saved project revision. Never invent one or re-run a write.
        if binding.revision == artifact.revision {
            scope?.outcomes.append(.existingState(artifact.id,revision:artifact.revision))
            verifyEffect(reply,cardEdit:scope?.edit != nil)
        } else {
            try verifyProject(artifact.id,reply,cardEdit:scope?.edit != nil)
        }
        taskControlReceipt = (binding.view,reply)
        return ["verified":true,"result":result,"current":now.filter { $0.key != "slot" }]
    }
}
