import Foundation

// Resolve the destination as usual. An optional complete revision can accompany
// that decision without exposing any project's program to the routing model.
@MainActor
enum CommandRevision {
    static var schema: [String:Any] {
        let text: [String:Any] = ["type":"string","minLength":1,"maxLength":240]
        let change: [String:Any] = ["type":"object","additionalProperties":false,
            "properties":["find":text,"replace":text],"required":["find","replace"]]
        let fields: [String:Any] = [
            "complete":["type":"boolean","description":"True only when this revision fulfills every part of the request."] as [String:Any],
            "title":["type":"string","minLength":1,"maxLength":60,"description":"New project name only if renaming the project itself."] as [String:Any],
            "text":["type":"array","minItems":1,"maxItems":8,"items":change] as [String:Any]
        ]
        return ["type":"object","additionalProperties":false,"properties":fields,"required":["complete"],
                "description":"Optional after choosing task and one existing project. Use only for a project rename or replacing whole, known static interface texts. Omit when uncertain or when behavior, data, inspection, explanation or other work is needed. Never guess existing wording."]
    }

    // An inapplicable proposal leaves the already resolved request intact. No
    // tools have run. The planner can inspect that same project before editing.
    static func proposal(_ raw: Any, for decision: CommandDecision, snapshot: CommandSnapshot, in model: AppModel) async throws -> ModelProposal? {
        guard snapshot.offersRevision, decision.action == .task, decision.newInstance != true,
              decision.source == nil, decision.additionalSources?.isEmpty != false,
              decision.includeOriginal != true, decision.resumeGoal == nil, !snapshot.hasCardFailure,
              let goals = decision.submission?.deliveries, goals.count == 1, let goal = goals.first,
              goal.evidence == .project, goal.operation == nil, goal.target == decision.target, let binding = goal.binding,
              goal.interactions?.isEmpty != false, goal.signals == nil,
              goal.clipboard == nil, goal.outputClipboard == nil, goal.filename == nil,
              let viewID = try snapshot.resolve(decision, in:model), model.runOwning(viewID) == nil,
              let view = model.work.view(viewID), view.layout == .single, view.closed != true,
              !view.hidden, view.composition == nil,
              view.selected == binding.artifact, let item = model.work.artifact(binding.artifact),
              item.revision == binding.revision, item.native == nil, item.definition.privateState == true,
              item.definition.actions.isEmpty, item.definition.runtime == nil, item.definition.apiData == nil,
              item.definition.journal == nil, item.definition.boundInputKey == nil,
              let app = model.work.design(item.id)?.markup?.program,
              view.markup == nil || view.markup?.program == app,
              app.sources?.isEmpty != false, app.dependencies?.isEmpty != false, app.live != true,
              !model.projectMounts.allObjects.contains(where: {
                  $0.id == viewID && ($0.view as? CardObjectView)?.objects.hasFocusedObject == true
              }),
              let fields = raw as? [String:Any], fields["complete"] as? Bool == true,
              (try? ToolContract.validate(fields,schema:schema)) != nil
        else { return nil }

        var input: [String:Any] = ["title":item.title, "complete":true, "patch":true]
        if let name = fields["title"] as? String {
            // A library alias takes precedence over this project's own title.
            guard model.libraryMetadata[viewID]?.name == nil, name != item.title,
                  !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return nil }
            input["title"] = name
        }
        if let changes = fields["text"] as? [[String:String]] {
            guard let edits = try await CardAppProbe.textEdits(changes, in:app, state:item.values) else { return nil }
            input["appEdit"] = ["edits":edits]
        }
        guard input["appEdit"] != nil || input["title"] as? String != item.title else { return nil }
        try Task.checkCancellation()
        let name = AgentToolName.presentUi.rawValue
        guard model.work.view(viewID)?.selected == binding.artifact,
              model.work.artifact(binding.artifact)?.revision == binding.revision,
              (try? ToolContract.arguments(name,input)) != nil,
              let tool = AgentToolRegistry.definitions.first(where: {
                  ($0["function"] as? [String:Any])?["name"] as? String == name
              }) else { return nil }
        let call = RequestStep(tool:name, arguments:JSONText.encode(input)).call
        return ModelProposal(response:["tool_calls":[call]], tools:[tool])
    }
}
