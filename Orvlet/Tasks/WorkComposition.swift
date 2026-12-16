import Foundation

struct ResultBinding: Codable, Hashable {
    let name: String
    let result: UUID
    let key: String
    var editable: Bool?

    @MainActor static let schema: [String:Any] = [
        "type":"array", "minItems":1, "maxItems":TaskSurface.stateLimit,
        "description":"Choose exact result IDs and public value keys from inspect_results. name is the unique local binding alias. Set editable only for a view of a declared input.",
        "items":["type":"object","required":["name","result","key"],"properties":[
            "name":["type":"string"],"result":["type":"string"],"key":["type":"string"],"editable":["type":"boolean"]
        ]] as [String:Any]
    ]

    @MainActor func resolve(in work: WorkRepository) throws -> String {
        guard name.range(of:#"^[A-Za-z][A-Za-z0-9_-]{0,31}$"#,options:.regularExpression) != nil,
              !["files","sources","title","status","detail","runtimeStatus","workSelection"].contains(name),
              let source = work.artifact(result), let value = source.exposedValues[key],
              editable != true || source.definition.fields.contains(key) else {
            throw ToolArgumentError(path:"$.resultBindings",issue:"Use a public retained field, a distinct alias and an existing result. Inspect the results again if a source changed.")
        }
        return value
    }
}

extension WorkArtifact {
    @MainActor var exposedValues: [String:String] {
        let state = AgentContext.modelValues(native?.state ?? values,definition:definition)
        return state.filter { !JevRequestTriage.containsSensitiveText($0.value) && !JevRequestTriage.containsSensitiveText($0.key) }
    }
}

struct WorkComposition: Codable, Equatable {
    struct Control: Codable, Equatable {
        let name: String
        let result: UUID
        let action: String
        var inputs: [String:String]?
    }
    let values: [ResultBinding]
    var controls: [Control]?

    @MainActor static let schema: [String:Any] = [
        "type":"object","required":["values"],
        "description":"For together, combine live fields and existing operations across native, API and local results. Supply markup binding aliases via data-bind, data-field for editable inputs, data-action for buttons, and compactHTML or glance for the capsule. Every listed result must be used. No fetching or execution on display.",
        "properties":[
            "values":ResultBinding.schema,
            "controls":["type":"array","maxItems":TaskSurface.actionLimit,"items":[
                "type":"object","required":["name","result","action"],"properties":[
                    "name":["type":"string"],"result":["type":"string"],"action":["type":"string"],
                    "inputs":["type":"object","additionalProperties":["type":"string"],
                              "description":"Map destination field names to value aliases. Local calculations can combine public readings. A field workflow or host-bound button needs an explicit click and fresh review. Never transfer attachments, credentials or history."] as [String:Any]
                ] as [String:Any]
            ] as [String:Any]] as [String:Any]
        ]
    ]

    @MainActor func surface(_ view: WorkView, in work: WorkRepository) throws -> TaskSurface {
        let actions = controls ?? []
        let members = Set(values.map(\.result) + actions.map(\.result))
        guard view.layout == .together, !values.isEmpty, let markup = view.markup, members == Set(view.artifacts),
              Set(values.map(\.name)).count == values.count,
              Set(actions.map(\.name)).count == actions.count else {
            throw ToolArgumentError(path:"$.composition",issue:"Use together, unique aliases, matching results and a bound layout.")
        }
        var state = [String:String]()
        for item in values { state[item.name] = try item.resolve(in:work) }
        let fields = values.filter { $0.editable == true }.map(\.name)
        let operations: [TaskSurfaceAction] = try actions.map { link in
            guard let target = work.artifact(link.result),
                  let operation = target.definition.actions.first(where: { $0.id == link.action }),
                  link.name != "selectWorkResult", markup.boundControlIDs.contains(link.name),
                  operation.workflow == nil || operation.workflow?.source == .field,
                  operation.folder == nil, operation.kind != .agent, operation.kind != .view,
                  target.native.map({ $0.kind == .timer || $0.mediaActions[link.action] != nil }) ?? true else {
                throw ToolArgumentError(path:"$.composition.controls",issue:"Bind an executable result action to a visible control. Use field workflows for reviewed transfers. Open the owning view for private files and agent handoffs.")
            }
            if operation.kind != .code || operation.requiresInteraction {
                let escaped = NSRegularExpression.escapedPattern(for:link.name)
                let automatic = #"\bdata-(?:change|input)\s*=\s*["']"# + escaped + #"["']"#
                guard (markup.html + markup.compactHTML).range(of:automatic,options:[.regularExpression,.caseInsensitive]) == nil else {
                    throw ToolArgumentError(path:"$.markup.html",issue:"Use an explicit click for a resource or network operation. Only local computations may run while typing.")
                }
            }
            if operation.workflow != nil, link.inputs?["input"] == nil {
                throw ToolArgumentError(path:"$.composition.controls.inputs",issue:"Choose an explicit public field for the workflow input.")
            }
            for (key,alias) in link.inputs ?? [:] {
                guard target.definition.fields.contains(key), let field = values.first(where: { $0.name == alias }),
                      operation.kind == .code || operation.workflow?.source == .field || (field.result == link.result && field.key == key && field.editable == true) else {
                    throw ToolArgumentError(path:"$.composition.controls.inputs",issue:"Bind a public field to a calculation or a reviewed field workflow. For a direct remote control, bind its own editable fields.")
                }
            }
            return TaskSurfaceAction(id:link.name,kind:.resource,operation:link.action)
        }
        var layout = markup
        if let height = view.height { layout.height = height }
        return TaskSurface(title:view.title,markup:layout,fields:fields,actions:operations,state:state)
    }
}

@MainActor
extension AppModel {
    func performComposedAction(_ view: WorkView, action: String, fields: [String:String], userInitiated: Bool) -> Task<Void,Never>? {
        guard userInitiated, view.closed != true, let composition = view.composition,
              let link = composition.controls?.first(where: { $0.name == action }),
              let target = work.artifact(link.result) else { return nil }
        do {
            let current = try composition.surface(view,in:work).validated()
            guard TaskValues.accepts(fields, declared: current.fields) else {
                throw AppError.message(userText("输入已变化，请重新检查字段。","The inputs changed. Check the fields again."))
            }
            let state = current.state.merging(fields) { _,new in new }
            let arguments = (link.inputs ?? [:]).compactMapValues { state[$0] }
            guard let operation = target.definition.actions.first(where:{ $0.id == link.action }),
                  arguments.count == (link.inputs ?? [:]).count else { throw PipelineFailure.targetUnavailable }
            if operation.workflow != nil || operation.hostCalls != nil {
                return Task { [weak self] in
                    guard let self else { return }
                    do {
                        let transfer = try await ProjectTransfer.authorize(model:self,source:view,target:target,owner:view.id,
                            action:operation,fields:arguments,origin:view.title,aliases:Set((link.inputs ?? [:]).values))
                        try Task.checkCancellation()
                        guard let job = self.performWorkOperation(link.result,action:link.action,fields:arguments,owner:view.id,
                                                                 userTitle:target.title,transfer:transfer) else { throw PipelineFailure.targetUnavailable }
                        await withTaskCancellationHandler(operation:{ await job.value },onCancel:{ job.cancel() })
                    } catch is CancellationError { return }
                    catch { self.reportTaskIssue(view.id,source:.interface,detail:error.localizedDescription) }
                }
            }
            return performWorkOperation(link.result,action:link.action,fields:arguments,owner:view.id,userTitle:target.title)
        } catch {
            reportTaskIssue(view.id,source:.interface,detail:error.localizedDescription)
            return nil
        }
    }
}

@MainActor
extension AgentController {
    func boundWorkerInput(_ input: [String:Any]) throws -> RequestObservations.WorkerInput {
        var worker = try observations.workerInput(input)
        let resources = try observations.workerResources(input)
        if !resources.isEmpty {
            guard worker.values["resources"] == nil else { throw ToolArgumentError(path:"$.input",issue:"resources is already bound.") }
            worker.values["resources"] = resources.mapValues(\.dataURL)
            worker.requiredReads.append("resources")
        }
        guard let raw = input["resultBindings"] else { return worker }
        let bindings = try JSONDecoder().decode([ResultBinding].self,from:JSONSerialization.data(withJSONObject:raw))
        var values = Set(worker.sourceValues ?? [])
        for binding in bindings {
            guard worker.values[binding.name] == nil, binding.editable != true,
                  let item = model.work.artifact(binding.result), item.issue == nil, item.runtimeIssue == nil else {
                throw ToolArgumentError(path:"$.resultBindings",issue:"Use distinct read-only aliases and available results. Resolve source errors first.")
            }
            let value = try binding.resolve(in:model.work)
            worker.values[binding.name] = value
            worker.requiredReads.append(binding.name)
            values.insert(value)
        }
        guard try JSONSerialization.data(withJSONObject:worker.values).count <= 128 * 1024 else {
            throw ToolArgumentError(path:"$.resultBindings",issue:"Choose smaller result fields for this computation.")
        }
        worker.sourceValues = values.sorted()
        worker.sourceNotes = [worker.sourceNotes,"Retained results"].filter { !$0.isEmpty }.joined(separator:" / ")
        return worker
    }
}
