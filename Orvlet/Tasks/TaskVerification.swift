import Foundation

enum TaskBehavior: String, Codable {
    case snapshot, live, advancing, interactive

    func requiresRuntime(for surface: TaskSurface) -> Bool {
        guard surface.runtime == nil else { return false }
        switch self {
        case .live: return surface.apiData?.refreshSeconds == nil
        case .advancing: return surface.markup.scene?.animated != true && surface.markup.program?.checks.contains(where: { $0.waitForChange != nil }) != true
        case .snapshot, .interactive: return false
        }
    }
}
struct TaskActionCheck: Codable {
    var action: String
    var input: [String: String]
    var expected: [String: String] = [:]
    var expectedError: String? = nil
    static let schema: [String: Any] = [
        "type": "array", "maxItems": TaskValues.keyLimit,
        "items": [
            "type": "object",
            "properties": [
                "action": ["type": "string"], "input": ["type": "object", "additionalProperties": ["type": "string"]],
                "expected": ["type": "object", "additionalProperties": ["type": "string"]],
                "expectedError": [
                    "type": "string",
                    "description":
                        "For an invalid-input check, a nonempty substring of the thrown error message; omit expected. Each handler still needs a successful changed-input check.",
                ],
            ], "required": ["action", "input"],
        ],
    ]
}
extension TaskActionCheck {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        action = try c.decode(String.self, forKey: .action)
        input = try c.decode([String: String].self, forKey: .input)
        expected = try c.decodeIfPresent([String: String].self, forKey: .expected) ?? [:]
        expectedError = try c.decodeIfPresent(String.self, forKey: .expectedError)
    }
}
@MainActor
enum TaskVerification {
    enum DefinitionOrigin { case generated, saved }
    static func checkedActionOutput(_ response: [String: Any], at path: String) throws -> [String: String] {
        do { _ = try GeneratedReminder.fromAction(response) }
        catch { throw ToolArgumentError(path: path, issue: "Invalid reminder from the handler. " + error.localizedDescription) }
        return try TaskValues.decode(response)
    }

    static func transitions(_ surface: TaskSurface, runtime: any TaskCodeExecuting) async throws -> String {
        let decoder = JSONDecoder()
        let items = try decoder.decode([String].self, from: Data((surface.state["items"] ?? "").utf8))
        var proof: [String: Any] = ["orderedValues": items, "initial": surface.state["currentValue"] ?? ""]
        let exhaustive = items.count * surface.actions.count <= 12
        for action in surface.actions {
            let targets = try decoder.decode([Int].self, from: Data((surface.state[action.id + "Targets"] ?? "").utf8))
            guard items.count == targets.count, targets.allSatisfy(items.indices.contains) else { throw PipelineFailure.presentation }
            if exhaustive {
                for index in items.indices {
                    var state = surface.state
                    state["activeIndex"] = String(index)
                    state["currentValue"] = items[index]
                    let response = try await runtime.run(code: action.code ?? "", input: [:], state: state, declaredInputs: [])
                    let result = try checkedActionOutput(response, at: "$.stateView.buttons")
                    guard result["activeIndex"] == String(targets[index]), result["currentValue"] == items[targets[index]]
                    else { throw PipelineFailure.presentation }
                }
            }
            proof[action.id] = targets
        }
        return (exhaustive ? "Executed every transition. " : "Compiled transition table. ") +
            "Each action maps every zero-based index to the following destination index: " + JSONText.encode(proof)
    }

    @discardableResult static func validateActions(
        _ surface: TaskSurface, runtime: any TaskCodeExecuting, required: Bool, origin: DefinitionOrigin = .generated
    ) async throws -> [String:String] {
        var fileChecks = [String:String]()
        let checks = surface.checks ?? []
        guard checks.count <= TaskValues.keyLimit else { throw ToolArgumentError(path: "$.checks", issue: "use at most \(TaskValues.keyLimit) representative action checks") }
        let actions = surface.actions.filter { $0.kind == .code }
        var verifiedHostActions = Set<String>()
        for action in actions {
            if let calls = action.hostCalls {
                _ = try ProgramInvocation.bindings(calls.map { try $0.object() },background:false,card:true)
            }
        }
        if required, !actions.isEmpty {
            let missing = Set(actions.map(\.id)).subtracting(checks.filter { $0.expectedError == nil }.map(\.action))
            guard missing.isEmpty else {
                throw ToolArgumentError(path: "$.checks", issue:
                    "Add a successful check for each missing action: \(missing.sorted().joined(separator: ", ")). Exercise a changed input, or for a state-only operation use empty input and expect the changed output."
                )
            }
            for action in actions where !surface.fields.isEmpty && origin == .generated {
                guard
                    checks.contains(where: { check in
                        check.action == action.id && check.expectedError == nil
                            && (check.input.contains(where: { surface.state[$0.key] != $0.value })
                                || check.input.isEmpty && check.expected.contains(where: {
                                    surface.markup.bindingKeys.contains($0.key) && surface.state[$0.key] != $0.value
                                }))
                    })
                else {
                    throw ToolArgumentError(path: "$.checks", issue: "Exercise " + action.id + " with changed input, or verify a visible state change with empty input.")
                }
            }
        }
        var rendered = Set<String>()
        var executed = Set<String>()
        for (index, check) in checks.enumerated() {
            let path = "$.checks[\(index)]"
            let expectedError = check.expectedError?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let action = actions.first(where: { $0.id == check.action }) else {
                throw ToolArgumentError(path: path + ".action", issue: "choose a declared code action: " + actions.map(\.id).joined(separator: ", "))
            }
            guard (!check.expected.isEmpty) != (expectedError != nil),
                expectedError.map({ !$0.isEmpty && $0.count <= 200 }) ?? true else {
                throw ToolArgumentError(path: path + ".expected", issue: "supply visible expected outputs for success, or expectedError for invalid input")
            }
            guard Set(check.input.keys).isSubset(of: Set(surface.fields)) else {
                throw ToolArgumentError(path: path + ".input", issue: "use the declared inputs: " + surface.fields.joined(separator: ", "))
            }
            let outputs = Set(surface.state.keys).union(surface.runtime?.keys ?? []).union(surface.markup.bindingKeys)
            guard Set(check.expected.keys).isSubset(of: outputs), check.expected.count <= TaskValues.keyLimit else {
                throw ToolArgumentError(path: path + ".expected", issue: "unknown output keys: " + Set(check.expected.keys).subtracting(outputs).sorted().joined(separator: ", "))
            }
            let signature = JSONText.encode([
                "action": check.action, "input": check.input, "expected": check.expected,
                "expectedError": expectedError ?? "",
            ])
            if !executed.insert(signature).inserted { continue }
            let input, output, result: [String:String]
            do {
                if let calls = action.hostCalls {
                    input = surface.state.filter { surface.fields.contains($0.key) }.merging(check.input) { _,new in new }
                    let base = surface.state.merging(input) { _,new in new }
                    let bindings = try ProgramInvocation.bindings(calls.map { try $0.object() },background:false,card:true)
                    let worker = ProgramInvocation.Worker(values:input,sourceValues:nil,sourceNotes:"",requiredReads:[])
                    var issued = false
                    let response = try await ProgramInvocation.drive(worker:worker,bindings:bindings,
                        current:{ try Task.checkCancellation() },revision:{ _ in nil },step:{ step in
                            if let worker = runtime as? TaskCodeRuntime {
                                return try await worker.calculate(code:action.code ?? "",input:step,state:base)
                            }
                            return try await runtime.run(code:action.code ?? "",input:step.values,state:base,declaredInputs:Array(step.values.keys))
                        },invoke:{ binding,_ in
                            guard let sample = binding.sample else { throw PipelineFailure.interpretation }
                            issued = true
                            return ["result":sample]
                        })
                    output = try checkedActionOutput(response,at:path)
                    result = base.merging(output) { _,new in new }
                    guard CardProgram.fits(result) else { throw ToolArgumentError(path:path,issue:"Project storage exceeded.") }
                    if issued {
                        verifiedHostActions.insert(action.id)
                        fileChecks[action.id] = "Simulated with fictional host receipts. No service or real file invoked."
                    }
                } else if let folder = action.folder {
                    input = check.input
                    let base = surface.state.merging(input) { _, new in new }
                    let proof = try await folder.probe(code: action.code ?? "", fields: input, state: base, runtime: runtime)
                    fileChecks[action.id, default: ""] += " " + proof.1
                    output = try checkedActionOutput(proof.0, at: path)
                    result = base.merging(output) { _, new in new }
                    guard CardProgram.fits(result) else { throw ToolArgumentError(path: path, issue: "Project storage exceeded.") }
                } else {
                    let run = try await LocalActionResult.run(action.code ?? "", fields: surface.fields, submitted: check.input,
                                                              state: surface.state, journal: surface.journal, runtime: runtime)
                    input = run.input
                    output = run.patch
                    result = run.values
                }
            } catch let error as TaskCodeError {
                if let expectedError, error.localizedDescription.contains(expectedError) { continue }
                throw ToolArgumentError(
                    path: path,
                    issue:
                        "Handler \(check.action) threw: \(error.localizedDescription). This is a check failure, not initialization. If rejection is intended, use expectedError instead of expected outputs."
                )
            }
            guard expectedError == nil else {
                throw ToolArgumentError(
                    path: path, issue: "Handler returned successfully but this check expected an error.")
            }
            guard output.keys.contains(where: { check.expected[$0] != nil }),
                check.expected.allSatisfy({ result[$0.key] == $0.value }) else {
                let actual = output.filter { check.expected[$0.key] != nil }
                throw ToolArgumentError(
                    path: path,
                    issue:
                        "Handler \(check.action) returned \(JSONText.encode(actual)); resulting checked values are \(JSONText.encode(result.filter { check.expected[$0.key] != nil })). Expected \(JSONText.encode(check.expected)). Verify at least one returned output. Input is an object with declared keys [\(surface.fields.joined(separator: ", "))]. Read input[fieldName]. Correct the logic or expected result without changing the user requirement."
                )
            }
            if RequestRun.current?.submission != nil, required, origin == .generated,
               surface.markup.program == nil, action.folder == nil, !surface.fields.isEmpty, action.workflow == nil,
               !rendered.contains(action.id), !CardMarkup.bindingKeys(in:surface.markup.html).isDisjoint(with:check.expected.keys),
               surface.markup.boundControlIDs.contains(action.id) {
                try await surface.markup.checkRenderedTransition(action:action.id,input:input,before:surface.state,after:result,expected:check.expected)
                rendered.insert(action.id)
                fileChecks[action.id,default:""] += " Rendered control submitted the checked fields; expanded view displayed the checked output."
            }
        }
        if required {
            for action in actions where action.hostCalls != nil && !verifiedHostActions.contains(action.id) {
                throw ToolArgumentError(path:"$.checks",issue:"Exercise the host request and use its fictional receipt in a successful output check.")
            }
        }
        return fileChecks
    }
    static func verify(_ id: UUID, intent: RequestIntent, model: AppModel,
                       preserving priorPhase: TaskRuntimeState.Phase? = nil) async throws {
        guard let task = model.sideTasks.first(where: { $0.id == id }), let surface = task.taskSurface else {
            throw PipelineFailure.execution
        }
        if intent.behavior.requiresRuntime(for: surface) {
            throw AppError.message(
                "The request needs continuing updates. A one-time run_code result or Refresh button is insufficient. Supply runtime sources/refresh and bind the live output to the presentation."
            )
        }
        if let spec = surface.runtime {
            let runtimeID = model.work.view(id)?.selected ?? id
            for zone in intent.timeZones {
                guard
                    spec.sources.contains(where: { $0.kind == .clock && $0.timeZone == zone && $0.format != .seconds })
                else {
                    throw AppError.message(
                        "The runtime must use the requested IANA time zone \(zone), with a zoned display format (time includes seconds); Unix epoch seconds ignore time zones."
                    )
                }
            }
            if let priorPhase, priorPhase == .paused || priorPhase == .stopped {
                guard model.runtimeTask(runtimeID)?.state.phase == priorPhase else { throw PipelineFailure.execution }
                guard intent.behavior != .advancing && intent.behavior != .live else {
                    throw ToolArgumentError(path: "$.behavior", issue: "The task is inactive. A saved change does not prove live updates. Preserve its phase unless the user asked to start it.")
                }
            } else {
                try await model.taskRuntime.verify(runtimeID)
            }
            if intent.behavior == .advancing && (spec.refresh?.intervalSeconds ?? 1) <= 3 {
                let bound = surface.markup.bindingKeys
                let before = model.taskRuntime.receipts[runtimeID]
                try await Task.sleep(for: .seconds(max(2.1, (spec.refresh?.intervalSeconds ?? 1) + 0.4)))
                let after = model.taskRuntime.receipts[runtimeID]
                guard before?.generation == after?.generation,
                    before?.values.filter({ bound.contains($0.key) })
                        != after?.values.filter({ bound.contains($0.key) })
                else {
                    throw AppError.message(
                        "The requested advancing value stayed unchanged. Use a running time/elapsed source, not frozen state or a manual refresh."
                    )
                }
            }
        }
        if intent.behavior == .interactive {
            guard !surface.actions.isEmpty || surface.markup.program != nil || surface.markup.scene?.animated == true else {
                throw AppError.message("The requested interactive tool has no actions.")
            }
        }
    }
}
