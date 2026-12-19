import Foundation

struct ModelProposal {
    let response: [String: Any]
    let tools: [[String: Any]]

    @MainActor static func answer(_ reply: String, authoredLinks: [String]? = nil) -> Self {
        let call = GoalSubmission.answerCall(reply, authoredLinks: authoredLinks)
        let finish = AgentToolRegistry.definitions.filter {
            ($0["function"] as? [String: Any])?["name"] as? String == "finish"
        }
        return Self(response: ["tool_calls": [call]], tools: finish)
    }
}

struct ActionBatch {
    struct Step {
        let id: String
        let action: PreparedAction
        let input: [String: Any]
        let signature: String
        let wire: [String: Any]
    }
    var steps: [Step] = []
}

@MainActor
extension AgentController {
    func prepareBatch(_ calls: [[String: Any]], tools: [[String: Any]], rejected: [String: ToolArgumentError] = [:],
                      inspecting: (String, [String: Any]) -> Void = { _, _ in }) throws -> ActionBatch {
        guard (1...8).contains(calls.count) else {
            throw AppError.message("Use a tool, or finish(answer/needs_input). Text alone cannot complete an action.")
        }
        let offered = tools.compactMap { $0["function"] as? [String:Any] }
        var batch = ActionBatch()
        var ids = Set<String>()
        var hasInterface = false
        for (index, call) in calls.enumerated() {
            guard let id = call["id"] as? String, !id.isEmpty, ids.insert(id).inserted,
                  var function = call["function"] as? [String: Any], var name = function["name"] as? String else {
                throw AppError.message("Use named functions with unique tool call IDs.")
            }
            var input = try ToolContract.payload(function["arguments"], tool: name)
            if let raw = input.removeValue(forKey:"deliveries"), !(raw is NSNull) {
                guard index == 0, RequestRun.current?.submission != nil else {
                    throw ToolArgumentError(path:"$.deliveries",issue:"Declare deliveries on the first call of the batch.")
                }
                let outputs = try DeliveryGoal.decode(raw).map { item in
                    try item.bound(in:model.work) { handle in
                        guard let id = UUID(uuidString:handle), let revision = executionLedger.observedRevisions[id],
                              item.canBind(id, revision:revision, in:model.work) else {
                            throw ToolArgumentError(path:"$.deliveries.target",issue:"Choose a current result ID from inspect_results.")
                        }
                        return DeliveryGoal.Binding(artifact:id,revision:revision)
                    }
                }
                try executionLedger.declare(outputs)
            }
            if RequestRun.current?.submission != nil && !executionLedger.declared {
                throw ToolArgumentError(path:"$.deliveries", issue:"Declare the requested outputs before execution, including a single deliverable.")
            }
            var amendingCardPatch = false
            if name == "repair_step" {
                guard offered.contains(where: { $0["name"] as? String == name }),
                      calls.count == 1, let previous = failedStep else {
                    throw AppError.message("Repair one retained step at a time.")
                }
                name = previous.name
                inspecting(name, previous.arguments)
                input = try previous.repaired(input) { amendingCardPatch = true }
            } else if name == "present_ui", let edit = input["appEdit"] as? [String:Any], edit["base"] is String,
                      let previous = failedStep, previous.cardDraft != nil {
                // A version reference denotes the entire proposal, including
                // its testing contract and bound handles, across either tool.
                input = try previous.repaired(["changes":input])
            }
            inspecting(name, input)
            let readingDraft = calls.count == 1 && name == "control_task" && input["operation"] as? String == "inspect"
                && input["draft"] is [String:Any] && failedStep?.cardDraft != nil
                && input.allSatisfy { ["operation","draft"].contains($0.key) || $0.value is NSNull }
            if let draft = failedStep, let revision = draft.draftOnly, name != "finish", !readingDraft {
                // A revision may replace or patch the definition, never redirect the write.
                guard calls.count == 1, name == draft.name, input["preview"] as? Bool != true,
                      executionLedger.deliveries.count == 1 || input["goal"] as? Int == draft.arguments["goal"] as? Int,
                      (input["additionalGoals"] as? [Int] ?? []) == (draft.arguments["additionalGoals"] as? [Int] ?? []) else {
                    throw ToolArgumentError(path:"$.goal",issue:"Revise the same draft for the same delivery.")
                }
                if case .field(let field) = revision {
                    let fixed = draft.arguments.filter { $0.key != field }
                    guard JSONText.encode(fixed) == JSONText.encode(input.filter { $0.key != field }) else {
                        throw ToolArgumentError(path:"$." + field,issue:"Change only the rejected field. Other inputs and authorization must remain unchanged.")
                    }
                }
            }
            guard let spec = offered.first(where:{ $0["name"] as? String == name }) else { throw AppError.message("Load this capability before using its tools.") }
            if recovery.exhausted(name, input) {
                let source = input["source"] as? [String: Any] ?? input
                let route = (source["url"] as? String).map(SourceReadFailure.route) ?? name
                throw AppError.message("Unavailable for this request: " + route + ". Use the available response or another source.")
            }
            let signature = RequestExecutionLedger.signature(name, input, goal: input["goal"] as? Int)
            if let previous = rejected[signature] {
                if name == "present_ui", let current = failedStep?.cardDraft,
                   let version = (input["appEdit"] as? [String:Any])?["base"] as? String,
                   previous.rejectedDraft != nil, !executionLedger.hasUnconfirmed {
                    try current.verify(version,agent:self)
                    throw previous
                }
                throw ToolArgumentError(path: previous.repairPath, issue: "these unchanged arguments already failed: " + previous.issue,
                                        checkFailure:previous.checkFailure, checkStep:previous.checkStep, reasonCode:previous.reasonCode)
            }
            var action: PreparedAction
            do {
                action = try prepareAction(name, input)
                action.amendingCardPatch = amendingCardPatch
                if let params = spec["parameters"] as? [String:Any],
                   let fields = params["properties"] as? [String:[String:Any]] {
                    for (key, field) in fields where field["enum"] != nil {
                        if let value = action.arguments[key] {
                            do { try ToolContract.validate(value,schema:field,path:"$." + key) }
                            catch { throw ToolArgumentError(path:"$." + key,issue:field["description"] as? String ?? "Choose an option available to this run.") }
                        }
                    }
                }
                _ = try executionLedger.resolveGoal(action.goal)
            } catch {
                if calls.count == 1, FailedStep.tools.contains(name) {
                    failedStep = FailedStep(name: name, arguments: input)
                }
                throw error
            }
            if [.handoffCodex, .develop, .runPython, .runCommand, .publishFiles, .discoverTools, .callTool].contains(action.tool) && calls.count > 1 {
                throw ToolArgumentError(path: "$.tool_calls", issue: "Run a draft alone and inspect its observations before choosing the next step")
            }
            if action.tool == .finish && index != calls.count - 1 {
                throw ToolArgumentError(path: "$.tool_calls", issue: "Finish must be the final step.")
            }
            if action.tool.capability.publishesInterface {
                guard !hasInterface else {
                    throw ToolArgumentError(path: "$.tool_calls", issue: "Publish executable interfaces sequentially. Arrange retained results together with present_results.")
                }
                hasInterface = true
            }
            var wire = call
            if function["name"] as? String != "repair_step" || failedStep?.cardDraft == nil {
                function["name"] = name
                function["arguments"] = JSONText.encode(input)
                wire["function"] = function
            }
            batch.steps.append(.init(id: id, action: action, input: input, signature: signature, wire: wire))
        }
        return batch
    }
}
