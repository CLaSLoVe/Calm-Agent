import AppKit

/// One reviewed transfer to a concrete project operation. The source view,
/// selected fields and destination revision are rechecked after user review.
@MainActor struct ProjectTransfer {
    let target:UUID
    let revision:Int
    let owner:UUID?
    let action:String
    let fields:[String:String]
    let purpose:String
    let isCurrent:@MainActor @Sendable () -> Bool

    func matches(_ item:WorkArtifact, action:String, fields:[String:String], owner:UUID?) -> Bool {
        item.id == target && item.revision == revision && self.owner == owner &&
            self.action == action && self.fields == fields && isCurrent()
    }

    static func authorize(model:AppModel, source:WorkView?, target:WorkArtifact, owner:UUID?,
                          action:TaskSurfaceAction, fields:[String:String], origin:String, aliases:Set<String> = [],
                          current:@escaping @MainActor @Sendable () -> Bool = { true }) async throws -> Self {
        let definition = target.definition
        guard definition.privateState != true, definition.boundInputKey == nil, action.folder == nil,
              action.kind == .code || action.workflow?.source == .field,
              action.workflow == nil || fields["input"] != nil, TaskValues.accepts(fields,declared:definition.fields),
              fields.values.allSatisfy({ CardInference.canShare($0) }) else {
            throw ToolArgumentError(path:"$.fields",issue:"Use public fields and a declared action. Attachments and private state require their original card.")
        }
        let endpoint = action.workflow?.usesModel == true ? model.settings.mainConnection.endpoint : nil
        let destination = endpoint.map { ($0.completionURL?.host ?? "") + " · " + $0.model }
        let purpose = origin + " → " + target.title + " · " + action.id
        let defaults = model.preferences
        let epoch = defaults.string(forKey:OperationReview.epochKey)
        let references = source?.composition?.values.filter { $0.result != target.id && aliases.contains($0.name) } ?? []
        let readings = try references.map { try $0.resolve(in:model.work) }
        let revisions = references.map { model.work.artifact($0.result)?.revision }
        let selected = source.flatMap { model.work.artifact($0.selected) }
        let open = owner.flatMap { model.work.view($0) }
        if let owner {
            guard let open, open.closed != true, open.artifacts.contains(target.id),
                  open.selected == target.id || open.layout == .together && open.id == source?.id &&
                  open.composition?.controls?.contains(where:{ $0.result == target.id && $0.action == action.id }) == true
            else { throw ToolArgumentError(path:"$.view",issue:"Select the exact open view and operation.") }
            guard open.id == owner else { throw PipelineFailure.targetUnavailable }
        }
        let valid:@MainActor @Sendable () -> Bool = {
            guard current(), defaults.string(forKey:OperationReview.epochKey) == epoch,
                  endpoint == nil || endpoint == model.settings.mainConnection.endpoint else { return false }
            if let open {
                guard let latest = model.work.view(open.id), latest.closed != true,
                      latest.artifacts == open.artifacts, latest.selected == open.selected,
                      latest.layout == open.layout, latest.composition == open.composition else { return false }
            }
            if let source {
                guard let live = model.work.view(source.id), live.closed != true, live.selected == source.selected,
                      live.composition == source.composition, live.artifacts == source.artifacts,
                      source.selected == target.id || model.work.artifact(source.selected)?.revision == selected?.revision,
                      references.map({ model.work.artifact($0.result)?.revision }) == revisions,
                      (try? references.map { try $0.resolve(in:model.work) }) == readings else { return false }
            }
            return true
        }
        var details:[String:Any] = ["fields":fields]
        if let program = action.workflow {
            details["steps"] = program.steps.map { $0.instruction ?? $0.op.rawValue }
        }
        let body = try JSONSerialization.data(withJSONObject:details,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
        // Passing these mapped public fields to a local worker adds no recipient.
        // Its host calls still review the actual destination and resolved payload.
        let review = OperationReview("Project",impact:endpoint == nil ? .boundLocal : .sensitive,
                                     target:target.id.uuidString,operation:action.id,
                                     payload:body,version:String(target.revision))
        try await review.authorize(model,alert:{
            let title = destination.map { model.userText("允许发送到 \($0)？","Allow sending to \($0)?") }
                ?? model.userText("允许在目标卡片执行？","Allow this card operation?")
            return OperationReview.preview(model,title:title,detail:purpose,contents:String(decoding:body,as:UTF8.self))
        },current:{ valid() && model.work.artifact(target.id)?.revision == target.revision })
        return Self(target:target.id,revision:target.revision,owner:owner,action:action.id,
                    fields:fields,purpose:purpose,isCurrent:valid)
    }
}
