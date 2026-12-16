import AppKit
import Foundation

@MainActor
enum ResultTools {
    static let inspectSchema = ToolSchema.function("inspect_results",
        "Discover saved projects, including closed views. Select by the human request and context. Ask if ambiguous. No project is run or displayed. For public readings request valuesFor with the exact result IDs.",
        ["objectsFor":["type":"string","description":"For a local edit of the current selection, pass the exact open view ID. Returns object handles and geometry or text offsets only. Use operate_result on that version."],
         "offset":["type":"integer","minimum":0,"description":"Page through retained results in groups of 12."],
         "valuesFor":["type":"array","items":["type":"string"],"maxItems":12,"description":"Return just these results with their public fields."] as [String:Any]], required:[])

    static let operationSchema = ToolSchema.function("operate_result",
        "Invoke an operation registered on a retained result. This works whether or not a card is visible. Use only the listed operation ID and changed inputs; the host keeps other inputs and updates every referencing view.",
        ["result":["type":"string"], "action":["type":"string"],
         "object":["type":"string","description":"Single-use handle from objectsFor. Use the returned result and action. String fields: replace(text) at selection, transform(code) on selected text only (local JS body reads input.text and returns {state:{text:...}}, no network), select(start,end) in UTF-16, setRegion(x,y,width,height) absolute integers, undo/redo without fields. Reinspect after changes."],
         "resolution":["type":"string","description":"When the inspected revision changed, review the new observation. Pass its offered resolution only to apply the same operation to that version."],
         "view":["type":"string","description":"For a reviewed field workflow or host action, select the exact open view from inspect_results and supply the intended fields. This requires fresh consent. File inputs remain in their original card."],
         "fields":["type":"object","additionalProperties":["type":"string"]],
         "complete":["type":"boolean"]], required:["result","action"])
    static let schema = ToolSchema.function("present_results",
        "Arrange retained results. Choose separate for independently kept results, together for a joint reading, select for one tool that switches among results. Use reopenView for an existing project or fork for an independent copy of its program. Omit both for a new arrangement.",
        ["results": ["type":"array", "minItems":1, "maxItems":TaskSurface.stateLimit, "items":["type":"string"], "description":"Result IDs returned by tools or listed in retainedResults."],
         "layout": ["type":"string", "enum":["separate","together","select"]],
         "reopenView": ["type":"string","description":"Exact view ID from inspect_results. Keep its original layout, ordered results and project data. Omit markup, composition, reminder and fork."],
         "fork": ["type":"object","description":"Only for an independent copy. Use separate with one forkable result, a fresh title and optional new state. Omitted state keys start empty. Never copy personal contents. Omit reopenView, markup, composition and reminder.",
                  "properties":["sourceView":["type":"string","description":"Exact source view to inherit its custom interface. Omit to use the base design."],
                                "testState":["type":"object","description":"Fictional examples for the copied checks, separate from real values.","additionalProperties":["type":"string"]] as [String:Any],
                                "state":["type":"object","additionalProperties":["type":"string"]] as [String:Any]]] as [String:Any],
         "composition": WorkComposition.schema,
         "markup": CardMarkup.schema,
         "reminder": CardReminderRule.schema,
         "title": ["type":"string", "maxLength":80],
         "complete": ["type":"boolean"]], required:["results","layout","title"])
}

@MainActor
extension AgentController {
    var resolvedResultView: UUID? {
        if let placement = requestIntent.placement, !placement.layout.usesExistingCard { return nil }
        return requestIntent.targetTaskID.flatMap(UUID.init(uuidString:)) ?? model.activeRequest?.submittedTaskID
    }
    func presentationDestination() -> UUID? {
        guard let id = resolvedResultView else { return nil }
        if let view = model.work.view(id), view.layout == .single, let native = model.work.artifact(view.selected)?.native,
           !(native.isFileCollection && native.id == id) { return nil }
        return id
    }
    private func auxiliaryViews() -> Set<UUID> {
        var hidden = Set<UUID>()
        if let id = resolvedResultView, let view = model.work.view(id), view.layout == .single,
            model.work.artifact(view.selected)?.native != nil, presentationDestination() == nil { hidden.insert(id) }
        if let run = RequestRun.current, let page = run.context?.browserResourceID,
            !run.initialResources.contains(page),
            let resource = model.sideTasks.first(where:{ $0.id == page }), !resource.isMediaTask {
            hidden.insert(page)
        }
        return hidden
    }

    func finishWorkPresentation(keeping published: Set<UUID>) {
        let hidden = auxiliaryViews()
        for id in hidden.subtracting(published) {
            model.work.hideView(id)
            if let i = model.sideTasks.firstIndex(where:{ $0.id == id }) { model.sideTasks[i].hidden = true }
        }
        model.commitTaskChanges()
    }
    func inspectResults(_ input: [String:Any]) -> [String:Any] {
        let selected = (input["valuesFor"] as? [String]).map { Set($0.compactMap(UUID.init(uuidString:))) }
        let offset = min(model.work.snapshot.artifacts.count,max(0,input["offset"] as? Int ?? 0))
        let ordered = model.work.snapshot.artifacts.values.filter { selected?.contains($0.id) ?? true }.sorted {
            $0.checked == $1.checked ? $0.id.uuidString < $1.id.uuidString : $0.checked > $1.checked
        }
        let start = selected == nil ? offset : 0
        let results = ordered.dropFirst(start).prefix(12)
        let rows = results.map { artifact -> [String:Any] in
            let views = model.work.snapshot.views.values.filter { $0.resourceOnly != true && $0.artifacts.contains(artifact.id) }
            executionLedger.observedRevisions[artifact.id] = artifact.revision
            var record: [String:Any] = ["id":artifact.id.uuidString, "revision":artifact.revision,"checked":ISO8601DateFormatter().string(from:artifact.checked),
             "inputs":artifact.definition.fields.filter { !JevRequestTriage.containsSensitiveText($0) },
             "actions":artifact.definition.actions.compactMap { action -> [String:String]? in
                 guard !JevRequestTriage.containsSensitiveText(action.id) else { return nil }
                 var entry = ["id":action.id,"kind":action.kind.rawValue]
                 if action.kind == .runtime, let operation = action.operation { entry["operation"] = operation }
                 if action.requiresInteraction { entry["access"] = "review current view and fields" }
                 return entry
             },
             "views":views.map { view -> [String:Any] in
                 ["id":view.id.uuidString,"hidden":view.hidden,"closed":view.closed == true,
                  "results":view.artifacts.map(\.uuidString),"layout":view.layout == .single ? "separate" : view.layout.rawValue]
             }]
            if !JevRequestTriage.containsSensitiveText(artifact.title) { record["title"] = artifact.title }
            if selected != nil { record["values"] = artifact.exposedValues.filter { $0.value.utf8.count <= 1000 } }
            if independentProgram(artifact) != nil {
                record["forkable"] = true
                record["stateKeys"] = artifact.values.keys.filter { !JevRequestTriage.containsSensitiveText($0) }.sorted()
            }
            return record
        }
        ToolExecutionScope.current?.observe(rows.map { $0.filter { $0.key != "checked" } })
        return ["total":ordered.count,"offset":start,"results":rows]
    }

    private func independentProgram(_ artifact: WorkArtifact, view: WorkView? = nil) -> CardProgram? {
        guard artifact.native == nil, artifact.file == nil, artifact.definition.apiData == nil,
              artifact.definition.runtime == nil, artifact.definition.journal == nil,
              artifact.definition.actions.allSatisfy({ action in
                  action.folder == nil && [.code, .workflow, .agent].contains(action.kind)
              }),
              let program = (view?.markup ?? model.work.design(artifact.id)?.markup)?.program,
              program.sources?.isEmpty != false else { return nil }
        return program
    }

    private func forkProject(_ source: WorkArtifact, title: String, options: [String:Any]) async throws -> [String:Any] {
        let state = options["state"] as? [String:String] ?? [:]
        let samples = options["testState"] as? [String:String] ?? [:]
        let view: WorkView?
        if let raw = options["sourceView"] {
            guard let handle = raw as? String, let id = UUID(uuidString: handle),
                  let saved = model.work.view(id), saved.artifacts == [source.id], saved.selected == source.id,
                  saved.resourceOnly != true else {
                throw ToolArgumentError(path:"$.fork.sourceView",issue:"Choose the exact single-project view.")
            }
            view = saved
        } else { view = nil }
        guard let original = independentProgram(source, view: view),
              Set(state.keys).union(samples.keys).isSubset(of:source.values.keys),
              CardProgram.fits(samples), !samples.values.contains(where: { JevRequestTriage.containsSensitiveText($0) }),
              source.definition.actions.allSatisfy({ $0.workflow == nil }) || state.keys.allSatisfy({ $0 != "result" && $0 != "workflowStatus" }) else {
            throw ToolArgumentError(path:"$.fork",issue:"Use one standalone forkable project with declared state keys. Rebind external dependencies explicitly in a new program.")
        }
        let revision = steeringRevision
        let initial = source.values.mapValues { _ in "" }.merging(state) { _,new in new }
        var program = original
        program.testState = initial.mapValues { _ in "" }.merging(samples) { _, new in new }
        let definition = source.definition
        let candidate = try TaskSurface(title:title,markup:program.markup(),fields:definition.fields,
            actions:definition.actions,state:initial,checks:definition.checks,attachmentTray:definition.attachmentTray,
            fileView:definition.fileView).validated()
        try await checkSurface(candidate,retainedWorkflow:definition.actions.compactMap(\.workflow).first)
        try await TaskVerification.validateActions(candidate,runtime:model.taskCode,required:true,origin:.saved)
        try Task.checkCancellation()
        guard revision == steeringRevision, model.work.artifact(source.id)?.revision == source.revision,
              original == independentProgram(source, view: view) else { throw CancellationError() }
        if let view {
            guard let current = model.work.view(view.id), current.artifacts == view.artifacts,
                  current.selected == view.selected, current.resourceOnly != true,
                  current.markup == view.markup else { throw CancellationError() }
        }
        let destination = UUID()
        let committed = try model.commitTaskSurface(candidate,id:destination,ticket:nil)
        guard let view = model.work.view(destination), view.selected != source.id else { throw EffectUnconfirmed() }
        try model.work.confirmDelivery(of:[view])
        activeTaskID = destination
        taskSurfaceReady = true
        try verifyProject(committed, title)
        return ["verified":true,"views":[destination.uuidString],"results":[view.selected.uuidString]]
    }

    func operateResult(_ input: [String:Any]) async throws -> [String:Any] {
        if input["object"] != nil { return try await operateCardObject(input) }
        guard let raw = input["result"] as? String, let id = UUID(uuidString: raw),
            let action = input["action"] as? String, let artifact = model.work.artifact(id),
            let operation = artifact.definition.actions.first(where: { $0.id == action }) else {
            throw ToolArgumentError(path:"$.action",issue:"use an available result operation")
        }
        let fields = input["fields"] as? [String:String] ?? [:]
        guard TaskValues.accepts(fields, declared: artifact.definition.fields) else {
            throw ToolArgumentError(path:"$.fields",issue:"use the operation's declared inputs")
        }
        if let previous = executionLedger.observedRevisions[id], previous != artifact.revision || input["resolution"] != nil {
            let arguments = input.filter { !["resolution","complete","goal"].contains($0.key) }
            let conflict = try ToolConflict(scope: executionLedger.conflictScope,
                operation: ["operate_result", try ToolConflict.version([arguments])], version: String(artifact.revision))
            let choice = conflict.choice("apply", object: raw)
            if input["resolution"] as? String != choice {
                ToolExecutionScope.current?.notApplied = true
                return ToolConflict.observation("conflict", ["result":raw, "previousRevision":previous,
                    "currentRevision":artifact.revision, "values":artifact.exposedValues.filter { $0.value.utf8.count <= 1000 },
                    "applyToCurrent":choice, "availableActions":["inspect_results","applyToCurrent"]])
            }
        } else if input["resolution"] != nil {
            throw ToolArgumentError(path:"$.resolution",issue:"Inspect this object in the current request before resolving a change.")
        }
        let source = model.activeRequest?.submittedTaskID.flatMap { model.work.view($0) }
        let crossProject = source.map { !$0.artifacts.contains(id) && artifact.native == nil } ?? false
        let reviewed = operation.requiresInteraction || crossProject
        var owner:UUID?
        if operation.requiresInteraction || (operation.workflow != nil && operation.workflow?.source != .field) {
            guard let rawView = input["view"] as? String, let viewID = UUID(uuidString:rawView),
                  let view = model.work.view(viewID), view.selected == id, view.closed != true else {
                throw ToolArgumentError(path:"$.view",issue:"Select the exact open view holding this operation.")
            }
            owner = viewID
        }
        var transfer:ProjectTransfer?
        if reviewed {
            guard executionLedger.observedRevisions[id] == artifact.revision, hasHumanInstruction else {
                throw ToolArgumentError(path:"$.result",issue:"Inspect the current project and bind the requested action before transferring data.")
            }
            let revision = steeringRevision, ledger = executionLedger
            transfer = try await ProjectTransfer.authorize(model:model,source:source,target:artifact,owner:owner,
                action:operation,fields:fields,origin:source?.title ?? "Ferrila",current:{
                    self.steeringRevision == revision && self.executionLedger === ledger && self.hasHumanInstruction
                })
        }
        if let native = artifact.native, native.isMediaTask {
            guard let media = native.mediaActions[action] else {
                throw ToolArgumentError(path: "$.action", issue: "use a registered media control")
            }
            if !model.sideTasks.contains(where: { $0.id == native.id }) {
                var resource = native
                resource.hidden = true
                model.sideTasks.append(resource)
            }
            ToolExecutionScope.current?.effectStarted = true
            try await model.performMusicControl(native.id, operation: media, requestedAt: requestStartedAt)
        } else if try await model.checkedWorkOperation(id, action: action, fields: fields, owner: owner, transfer:transfer) == nil {
            return ["accepted":true,"result":raw,"status":"Handed off"]
        }
        try Task.checkCancellation()
        guard let updated = model.work.artifact(id) else {
            throw AppError.message("The operation could not be verified; the earlier result remains saved.")
        }
        if operation.kind == .runtime, !fields.allSatisfy({ updated.values[$0.key] == $0.value }) {
            throw ToolArgumentError(path:"$.fields",issue:"runtime inputs were not accepted; use the registered choices")
        }
        if operation.kind == .remote { freshSourceLoaded = true }
        executionLedger.observedRevisions[id] = updated.revision
        RequestRun.current?.retainResult(id,needsView:false)
        try verifyProject(updated.id, updated.title)
        return ["verified":true,"result":raw,"values":updated.exposedValues]
    }
    func presentResults(_ input: [String:Any]) async throws -> [String:Any] {
        guard let raw = input["results"] as? [String], let layout = input["layout"] as? String,
            let title = input["title"] as? String else { throw AppError.message("Select retained results and a layout.") }
        let ids = raw.compactMap(UUID.init(uuidString:))
        let available = Set(model.work.snapshot.artifacts.keys)
        guard ids.count == raw.count, Set(ids).isSubset(of: available) else {
            throw ToolArgumentError(path:"$.results", issue:"use saved result IDs returned by acquisition or inspect_results")
        }
        let target = presentationDestination()
        if input["reopenView"] != nil || input["fork"] != nil {
            guard focusedEditID == nil, input["composition"] == nil, input["markup"] == nil, input["reminder"] == nil else {
                throw ToolArgumentError(path:"$.results",issue:"Reopen or fork separately from editing an existing interface.")
            }
            if let fork = input["fork"] as? [String:Any] {
                guard input["reopenView"] == nil, layout == "separate", ids.count == 1,
                      let source = model.work.artifact(ids[0]) else {
                    throw ToolArgumentError(path:"$.fork",issue:"Choose one standalone source and layout separate.")
                }
                return try await forkProject(source, title: title, options: fork)
            }
            guard let handle = input["reopenView"] as? String, let id = UUID(uuidString:handle),
                  var existing = model.work.view(id), existing.resourceOnly != true,
                  existing.artifacts == ids, layout == (existing.layout == .single ? "separate" : existing.layout.rawValue) else {
                throw ToolArgumentError(path:"$.reopenView",issue:"Use the exact saved view, layout and ordered result IDs from inspect_results.")
            }
            let restoring = existing.closed == true || existing.hidden
            existing.closed = nil
            existing.hidden = false
            if model.work.artifact(existing.selected)?.native == nil { _ = try model.surfaceForView(existing).validated() }
            return try await publishResults([existing],ids:raw,title:existing.title,reopen:restoring)
        }
        if let focusedEditID {
            guard target == focusedEditID, layout == "together", model.work.view(focusedEditID)?.artifacts == ids else {
                throw ToolArgumentError(path:"$.results",issue:"Keep the selected view and its original sources for a focused edit.")
            }
        }
        let rule = try CardReminderRule.decode(input["reminder"])
        let composition = try input["composition"].map { try JSONDecoder().decode(WorkComposition.self,from:JSONSerialization.data(withJSONObject:$0)) }
        let markup = try input["markup"].map { try JSONDecoder().decode(CardMarkup.self,from:JSONSerialization.data(withJSONObject:$0)) }
        if layout != "together", composition != nil || markup != nil {
            throw ToolArgumentError(path:"$.layout",issue:"Use together for a shared layout or cross-result controls.")
        }
        let views = try model.prepareWorkViews(ids, layout: layout == "separate" ? .single : layout == "select" ? .select : .together,
            title: title, destination: target, reminder: rule, composition:composition, markup:markup)
        if let run = RequestRun.current, target == nil, composition == nil, markup == nil, rule == nil,
           !views.isEmpty, views.allSatisfy({ proposed in
               guard run.publishedViewIDs.contains(proposed.id), let live = model.work.view(proposed.id) else { return false }
               return !live.hidden && live.closed != true && live.layout == proposed.layout &&
                   live.artifacts == proposed.artifacts && live.selected == proposed.selected && live.title == proposed.title
           }) {
            for id in ids {
                if let file = model.work.artifact(id)?.file { _ = try file.existingURL() }
            }
            try model.work.confirmDelivery(of:views)
            run.markPresented(ids)
            taskSurfaceReady = true
            verifyPresentation(views, title)
            return ["verified":true,"unchanged":true,"views":views.map { $0.id.uuidString },"results":raw]
        }
        return try await publishResults(views,ids:raw,title:title)
    }

    private func publishResults(_ views: [WorkView], ids: [String], title: String, reopen: Bool? = nil) async throws -> [String:Any] {
        let results = Set(ids.compactMap(UUID.init(uuidString:)))
        for view in views {
            if view.layout != .together, let file = model.work.artifact(view.selected)?.file {
                _ = try file.existingURL()
            }
            if let bindings = view.composition {
                guard bindings.values.allSatisfy({ results.contains($0.result) }),
                      (bindings.controls ?? []).allSatisfy({ results.contains($0.result) }) else {
                    throw PipelineFailure.targetUnavailable
                }
            }
        }
        try Task.checkCancellation()
        let viewIDs = try model.publishWorkViews(views)
        if let reopen, let id = viewIDs.first {
            try await model.revealProject(id, restored:reopen)
        }
        finishWorkPresentation(keeping:Set(viewIDs))
        taskSurfaceReady = true
        if let id = viewIDs.first { activeTaskID = id }
        verifyPresentation(views, title)
        return ["verified":true,"views":viewIDs.map(\.uuidString),"results":ids]
    }
}
