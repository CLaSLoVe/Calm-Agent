import Foundation
import CryptoKit

struct FailedStep {
    static let tools: Set<String> = ["present_ui", "query_api", "build_data_tool", "run_code", "compose_ui"]
    let name: String
    let arguments: [String: Any]
    let callID: String?
    let cardDraft: ProgramWorkspace.CardDraft?
    private let completeArguments: [String:Any]?
    // Once the normal replan is spent, only the rejected draft can be revised.
    var draftOnly: DraftScope?
    @MainActor init(name: String, arguments: [String: Any], callID: String? = nil,
                    cardDraft: ProgramWorkspace.CardDraft? = nil, previous: FailedStep? = nil) {
        self.name = name
        self.callID = callID
        self.arguments = ToolContract.normalizedCardArguments(name, arguments)
        self.cardDraft = cardDraft
        // An invalid delta may also have changed checks, bindings or options.
        // Keep those changes only for an explicit correction of that same delta.
        if let cardDraft, cardDraft.applied {
            completeArguments = self.arguments
        } else if let cardDraft, previous?.cardDraft?.version == cardDraft.version {
            completeArguments = previous?.completeArguments
        } else { completeArguments = nil }
    }

    // Only the most recent tool batch is guaranteed to survive history
    // compaction. Compare the actual provider input, including JSON types.
    @MainActor func isInLatestBatch(_ turns: [AgentHistory.Message], endpoint: Endpoint) -> Bool {
        guard let callID, let turn = turns.last(where: { $0["tool_calls"] != nil }),
              turn["role"] as? String == "assistant",
              let expected = try? JSONSerialization.data(withJSONObject: arguments, options: .sortedKeys) else { return false }
        func sameArguments(_ value: Any?) -> Bool {
            let decoded: Any?
            if let raw = value as? String {
                if raw.utf8.elementsEqual(expected) { return true }
                decoded = try? JSONSerialization.jsonObject(with: Data(raw.utf8))
            } else { decoded = value }
            guard let object = decoded as? [String:Any] else { return false }
            return (try? JSONSerialization.data(withJSONObject:object, options:.sortedKeys)) == expected
        }
        if let items = ModelWire.history(turn, endpoint:endpoint) {
            return items.contains { item in
                guard item["name"] as? String == name else { return false }
                switch item["type"] as? String {
                case "function_call": return item["call_id"] as? String == callID && sameArguments(item["arguments"])
                case "tool_use": return item["id"] as? String == callID && sameArguments(item["input"])
                default: return false
                }
            }
        }
        guard let calls = turn["tool_calls"] as? [AgentHistory.Message] else { return false }
        return calls.contains { call in
            guard call["id"] as? String == callID, let function = call["function"] as? AgentHistory.Message,
                  function["name"] as? String == name else { return false }
            return sameArguments(function["arguments"])
        }
    }

    static let schema = ToolSchema.function("repair_step",
        "Repair the retained failed tool call. Patch only the affected arguments. Use the exact reported field path as a changes key to replace one value, including a single array item. For example a key named $.actions[0].code replaces only that handler body. Nested object patches also merge. Other arguments and verified work are preserved. Send changes as an object. Set an unexpected key to null to remove it. Example: {\u{22}checks\u{22}:[...]}. The host reruns validation before publishing.",
        ["changes": ["type": ["object", "string"]]], required: ["changes"])

    // A rejected full program still belongs to this proposal. An edit of a
    // saved project has a separate, versioned base and uses changes.appEdit.
    var retainedApp: [String:Any]? {
        guard name == "present_ui", cardDraft == nil, arguments["appEdit"] == nil else { return nil }
        if case .field(let key) = draftOnly, key != "app" { return nil }
        return arguments["app"] as? [String:Any]
    }

    func repaired(_ input: [String: Any], amending: () -> Void = {}) throws -> [String: Any] {
        let raw: [String: Any]?
        if let patch = input["changes"] as? [String: Any] { raw = patch }
        else if let encoded = input["changes"] as? String, encoded.utf8.count <= 120_000 {
            raw = try JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any]
        } else { raw = nil }
        guard var changes = raw, JSONText.encode(changes).utf8.count <= 120_000 else { throw ToolArgumentError(path: "$.changes", issue: "supply the corrected argument(s) as a JSON object") }
        if name == "present_ui", let edits = changes["edits"] {
            guard let app = retainedApp, changes.count == 1,
                  let edits = edits as? [[String:String]],
                  edits.allSatisfy({ Set($0.keys) == ["part","find","replace"] }) else {
                throw ToolArgumentError(path:"$.changes.edits", issue:"Use edits alone on a retained full app. Each edit needs part, find and replace.")
            }
            let sections = app.filter { CardProgram.editableParts.contains($0.key) }.compactMapValues { $0 as? String }
            // Merge just the code back into the original call. All checks,
            // state and resource bindings go through normal validation again.
            changes = ["app":try CardProgram.applying(["edits":edits], to:sections, at:"$.changes")]
        }
        func merge(_ previous: [String: Any], _ patch: [String: Any]) -> [String: Any] {
            var result = previous
            for (key, value) in patch {
                if value is NSNull { result.removeValue(forKey: key) }
                else if let nested = value as? [String: Any], let old = result[key] as? [String: Any] {
                    result[key] = merge(old, nested)
                } else { result[key] = value }
            }
            return result
        }
        var fields: [String: Any] = [:]
        var paths: [String: Any] = [:]
        var bindings = Set<String>()
        let editing = name == "present_ui" && arguments["appEdit"] != nil && arguments["app"] == nil
        for (key, value) in changes {
            let name = key.hasPrefix("$.") ? String(key.dropFirst(2)) : key.hasPrefix(".") ? String(key.dropFirst()) : key
            if ["goal","additionalGoals"].contains(name), !bindings.insert(name).inserted {
                throw ToolArgumentError(path:"$." + name,issue:"Supply the binding once in changes.",reasonCode:"duplicate_binding")
            }
            if !key.contains(".") && !key.contains("[") { fields[key] = value; continue }
            let path = editing ? CardProgram.editPath("$." + name) : "$." + name
            guard paths[path] == nil else {
                throw ToolArgumentError(path:path,issue:"Supply each corrected field once.",reasonCode:"duplicate_binding")
            }
            paths[path] = value
        }
        // The model may bind the repair itself. Never silently reuse a different retained index.
        for key in ["goal","additionalGoals"] {
            guard let value = input[key], !(value is NSNull) else { continue }
            let path = "$." + key
            guard fields[key] == nil, paths[path] == nil, !paths.keys.contains(where: { $0.hasPrefix(path + "[") }) else {
                throw ToolArgumentError(path:path,issue:"Supply this binding once, on the repair or in changes.",reasonCode:"duplicate_binding")
            }
            fields[key] = value
        }
        guard !fields.isEmpty || !paths.isEmpty else { throw ToolArgumentError(path:"$.changes",issue:"Supply a correction.") }
        var retained = arguments
        if let cardDraft {
            // An indexed correction amends the submitted delta. A fresh delta
            // starts from the last whole candidate, never from half a patch.
            let indexed = paths.keys.contains { $0.hasPrefix("$.appEdit.edits[") }
            if !indexed { retained = completeArguments ?? retained }
            var edit = retained["appEdit"] as? [String:Any] ?? [:]
            edit["base"] = cardDraft.version
            if indexed {
                amending()
            } else {
                edit["edits"] = nil
                for part in CardProgram.editableParts { edit[part] = nil }
            }
            retained["appEdit"] = edit
        }
        var patched = merge(retained, fields)
        var inherited: [String:Any]?
        for path in paths.keys.sorted() {
            guard path.range(of: #"^\$(?:\.[A-Za-z_][A-Za-z0-9_-]*|\[[0-9]{1,4}\])+$"#, options: .regularExpression) != nil else {
                throw ToolArgumentError(path: "$.changes", issue: "use the exact reported field path")
            }
            let keys = path.dropFirst().split { ".[]".contains($0) }.map(String.init)
            // Load only a missing parent of a nested correction. Explicit
            // changes, including arrays from earlier proposals, take priority.
            if let cardDraft, keys.count > 2, keys[0] == "appEdit",
               var edit = patched["appEdit"] as? [String:Any], edit[keys[1]] == nil {
                if inherited == nil { inherited = try cardDraft.baseline.editFields() }
                edit[keys[1]] = inherited?[keys[1]]
                patched["appEdit"] = edit
            }
            let invalid = ToolArgumentError(path: path, issue: "the retained definition has no such parent or array index")
            func replace(_ current: Any, at index: Int) throws -> Any {
                guard index < keys.count else { return paths[path]! }
                let key = keys[index]
                if var object = current as? [String: Any] {
                    guard let old = object[key] ?? (index == keys.count - 1 ? NSNull() : nil) else { throw invalid }
                    let next = try replace(old, at: index + 1)
                    object[key] = next is NSNull ? nil : next
                    return object
                }
                if var array = current as? [Any], let position = Int(key), array.indices.contains(position) {
                    array[position] = try replace(array[position], at: index + 1)
                    return array
                }
                throw invalid
            }
            patched = try replace(patched, at: 0) as! [String: Any]
        }
        if let cardDraft, var edit = patched["appEdit"] as? [String:Any] {
            if edit["base"] == nil { edit["base"] = cardDraft.version }
            patched["appEdit"] = edit
        }
        return patched
    }
}

struct SourceReadFailure: LocalizedError {
    let url: String
    let reason: String
    var allowsCorrection = false
    var hostUnavailable = false
    var accessStatus: Int? = nil
    struct Failure {
        let url:String
        let category:String
        let detail:String
        // nil means the transport or access check failed for the whole URL.
        var representation:String? = nil
    }
    var failures: [Failure] = []
    var errorDescription: String? { reason }
    static func route(_ raw: String) -> String {
        guard let url = URLComponents(string: raw) else { return raw }
        let query = url.percentEncodedQuery.map { value in
            "?" + SHA256.hash(data:Data(value.utf8)).prefix(12).map { String(format:"%02x",$0) }.joined()
        } ?? ""
        let port = url.port.flatMap { $0 == 443 ? nil : ":" + String($0) } ?? ""
        return (url.host?.lowercased() ?? "") + port + (url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath) + query
    }
}

struct RequestRecovery {
    var siteDestination: String?
    private var failures: [String: Int] = [:]
    private var observedSteps = Set<String>()
    private var observedFacts = Set<Data>()
    private(set) var progressCount = 0
    private(set) var replanned = false
    // The initial proposal counts. Inspections and tool changes cannot replenish this allowance.
    private(set) var remainingDrafts = 5
    mutating func rejectDraft() -> Bool {
        guard remainingDrafts > 0 else { return false }
        remainingDrafts -= 1
        return remainingDrafts > 0
    }
    private var skippedObservationAt: Int?

    mutating func skipUnavailableObservation() -> Bool {
        guard skippedObservationAt != progressCount, !replanned else { return false }
        skippedObservationAt = progressCount
        return true
    }

    mutating func observed(_ tool: AgentToolName, signature: String, result: [String: Any],
                           proof: ToolVerification?, facts: Set<Data>? = nil) -> Bool {
        // Reading back a project cannot change an already declared binding or
        // earn another retry for the same failed assignment.
        if repairingBinding && replanned && (tool == .inspectResults || (tool == .controlTask && proof == nil)) { return false }
        guard tool != .finish, tool != .loadTools, tool != .discoverTools,
              result["superseded"] as? Bool != true, result["status"] as? String != "unchanged" else { return false }
        if let facts {
            guard !facts.isSubset(of:observedFacts) else { return false }
            observedFacts.formUnion(facts)
        } else {
            let confirmed = proof?.needsInput == false || result["verified"] as? Bool == true ||
                result["observation"] is String || result["run_id"] is String ||
                (result["context_kind"] as? String == "page" && result["error"] == nil) ||
                result["passed"] as? Bool == true || (result["exit"] as? NSNumber)?.intValue == 0
            guard confirmed, observedSteps.insert(signature).inserted else { return false }
        }
        progressCount += 1
        replanned = false
        repairingBinding = false
        return true
    }
    private var unavailableExecutables = Set<String>()
    // Four failed rounds leave room for two blocked routes and an independent
    // third attempt. This allowance is never renewed by progress or tool changes.
    private(set) var remainingExploration = 4
    mutating func noteUnavailable(source:SourceReadFailure?, executable:UnavailableExecutable?) -> Bool {
        guard remainingExploration > 0 else { return false }
        if let source {
            // Changing a decoder or offset uses the shared repair, never a new acquisition allowance.
            if !source.failures.isEmpty && source.failures.allSatisfy({ $0.representation != nil }) { return false }
            let urls = source.failures.isEmpty ? [source.url] : source.failures.map(\.url)
            guard urls.contains(where:{ !sourceUnavailable($0) }) else { return false }
        } else if let executable {
            guard unavailableExecutables.insert(executable.identity).inserted else { return false }
        } else { return false }
        remainingExploration -= 1
        return true
    }

    private var unavailableReads = Set<String>()
    private var unavailableSources = Set<String>()
    private var unavailableHosts = Set<String>()
    private var failedReads = [[String:String]]()
    var sourceRecoveryContext: [String: Any]? {
        guard !unavailableSources.isEmpty || !failedReads.isEmpty else { return nil }
        return ["unavailableRoutes": unavailableSources.sorted(), "unavailableHosts": unavailableHosts.sorted(), "failedReads":failedReads]
    }
    private(set) var definitionFailures = 0
    var lastDefinitionIssue: String?
    var repairingBinding = false
    mutating func sourceFailed(_ failure: SourceReadFailure) {
        recordSourceFailures(failure.failures.isEmpty
            ? [.init(url:failure.url,category:"source",detail:failure.reason)] : failure.failures)
        if failure.hostUnavailable, let host = URL(string: failure.url)?.host?.lowercased() { unavailableHosts.insert(host) }
        switched = true
    }
    private mutating func recordSourceFailures(_ failures:[SourceReadFailure.Failure]) {
        for entry in failures {
            let route = SourceReadFailure.route(entry.url)
            if let representation = entry.representation { unavailableReads.insert(route + "#" + representation) }
            else { unavailableSources.insert(route) }
            var detail = ["route":route, "category":entry.category, "detail":String(entry.detail.prefix(180))]
            detail["representation"] = entry.representation
            failedReads.append(detail)
        }
        failedReads = Array(failedReads.suffix(32))
    }
    mutating func sourceSucceeded(partialFailures:[SourceReadFailure.Failure] = []) {
        recordSourceFailures(partialFailures)
    }
    static func representation(_ input:[String:Any]) -> String {
        input["raw"] as? Bool == true ? "raw" : "document@" + String(input["byteOffset"] as? Int ?? 0)
    }
    func readUnavailable(_ url:String, _ input:[String:Any]) -> Bool {
        sourceUnavailable(url) || unavailableReads.contains(SourceReadFailure.route(url) + "#" + Self.representation(input))
    }
    func sourceUnavailable(_ raw: String) -> Bool {
        unavailableSources.contains(SourceReadFailure.route(raw)) || URL(string: raw)?.host.map { unavailableHosts.contains($0.lowercased()) } == true
    }

    private(set) var total = 0
    private(set) var switched = false
    private(set) var lastTool: String?
    private(set) var needsSourceReading = false
    private var expectedValues = Set<String>()
    private var needsTimedRecipe = false

    func validateSnapshot(_ sourceValues: [String], requirements: [OutcomeRequirement]) throws {
        guard !needsTimedRecipe else {
            throw ToolArgumentError(path: "$.bindings", issue: "the requested recipe needs freshness or recurring updates; verify them with a source recipe")
        }
        try validateIdentity(sourceValues, requirements: requirements)
    }

    func validateIdentity(_ sourceValues: [String], requirements: [OutcomeRequirement]) throws {
        let missing = expectedValues.filter { expected in !sourceValues.contains { $0.caseInsensitiveCompare(expected) == .orderedSame } }
        let unproven = requirements.filter { requirement in
            !sourceValues.contains { text in requirement.anyOf.contains { OutcomeEvidence.matches(text, expected: $0) } }
        }
        guard missing.isEmpty, unproven.isEmpty else {
            throw ToolArgumentError(path: "$.bindings", issue: "bind identity and qualifier fields from the contributing sources as well as measurements: "
                + (missing.sorted() + unproven.map(\.label)).joined(separator: ", "))
        }
    }
    private var rejectedMethod: String?
    @MainActor mutating func starting(_ tool: String, _ arguments: [String: Any]) {
        guard let rejectedMethod, !["load_tools", "discover_tools", "finish"].contains(tool),
            method(tool, arguments) != rejectedMethod else { return }
        self.rejectedMethod = nil
    }
    var requiresVerifiedResult: Bool { lastTool != nil }

    @MainActor private func method(_ tool: String, _ arguments: [String: Any]) -> String {
        RequestExecutionLedger.signature(tool, ToolContract.normalizedCardArguments(tool, arguments), goal:nil)
    }

    @MainActor func exhausted(_ tool: String, _ arguments: [String: Any]) -> Bool {
        if let executable = arguments["executable"] as? String, unavailableExecutables.contains((executable as NSString).lastPathComponent),
           LocalProgram.executable(executable) == nil { return true }
        if let urls = arguments["urls"] as? [String], !urls.isEmpty, urls.allSatisfy({ readUnavailable($0,arguments) }) { return true }
        if ["query_api", "read_value", "inspect_api"].contains(tool) {
            let source = arguments["source"] as? [String: Any] ?? arguments
            var raw = source["url"] as? String ?? ""
            for (key, value) in source["inputs"] as? [String: String] ?? [:] {
                raw = raw.replacingOccurrences(of: "{" + key + "}", with: value)
            }
            if sourceUnavailable(raw) { return true }
        }
        return rejectedMethod == method(tool, arguments)
    }

    @MainActor mutating func record(_ tool: String, _ arguments: [String: Any], definitionIssue: Bool = false) -> Int {
        let key = method(tool, arguments) + (definitionIssue ? "/definition/" + JSONText.encode(arguments) : "")
        failures[key, default: 0] += 1
        replanned = true
        if definitionIssue { definitionFailures += 1 } else { total += 1 }
        if ["read_value", "query_api", "build_data_tool", "inspect_api"].contains(tool) {
            needsSourceReading = true
            let source = arguments["source"] as? [String: Any] ?? arguments
            needsTimedRecipe = needsTimedRecipe || source["maxAgeSeconds"] is NSNumber || source["refreshSeconds"] is NSNumber
            let expectations = source["expectations"] as? [String: String] ?? [:]
            let inputs = source["inputs"] as? [String: String] ?? [:]
            for var value in expectations.values {
                for (name, parameter) in inputs { value = value.replacingOccurrences(of: "{" + name + "}", with: parameter) }
                expectedValues.insert(value)
            }
            if let expected = source["expectedIdentity"] as? String { expectedValues.insert(expected) }
            for qualifier in source["qualifiers"] as? [[String: String]] ?? [] {
                if let expected = qualifier["expected"] { expectedValues.insert(expected) }
            }
        }
        if !["finish", "load_tools", "arguments"].contains(tool) { lastTool = tool }
        if !definitionIssue && !["finish","load_tools","arguments"].contains(tool) {
            rejectedMethod = method(tool,arguments)
            switched = true
        }

        return failures[key, default: 0]
    }
}

extension AgentController {
    func recoverOrPause(_ error:Error, tool:String, arguments:[String:Any]) async throws -> String {
        if executionLedger.awaitingReceipt { throw EffectUnconfirmed() }
        try Task.checkCancellation()
        // A withheld observation is a result of the inspection. No work was submitted for repair.
        if (error as? ToolArgumentError)?.observationUnavailable == true,
           DecisionLimit.budget?.retried != true,
           recovery.skipUnavailableObservation() {
            failedStep = nil
            Diagnostics.record("observation_unavailable", ["name":tool,"stage":"withheld"])
            return "The optional observation is unavailable. Do not repeat it or infer its contents. Continue with permitted evidence and verify the actual result. No action was applied."
        }
        return try recover(error,tool:tool,arguments:arguments)
    }

    private static func definitionRejected(_ error: Error) -> Bool {
        error is ToolArgumentError || error is DecodingError || error is CardLayoutFailure || error is TaskCodeError
    }

    func recover(_ error: Error, tool: String, arguments: [String: Any]) throws -> String {
        try Task.checkCancellation()
        if error is ProviderStop { throw error }
        // Only an actual failed read or a failed capability lookup can establish
        // an independent dead end. A proposed tool or changed payload cannot.
        let acquisition = (error as? SourceReadFailure).flatMap { $0.allowsCorrection ? nil : $0 }
        let novel = recovery.noteUnavailable(source:acquisition, executable:error as? UnavailableExecutable)
        let repairAvailable = !recovery.replanned && DecisionLimit.budget?.retried != true
        // The dispatcher turns a failure after an issued write into EffectUnconfirmed.
        // Only a retained, locally checked proposal can use the extra revisions.
        let draft = failedStep?.name == tool && !executionLedger.awaitingReceipt
            ? (error as? ToolArgumentError)?.rejectedDraft : nil
        if draft != nil && !recovery.rejectDraft() { throw RecoveryLimit(tool:tool, cause:error) }
        if repairAvailable {
            try DecisionLimit.claimRetry()
        } else if let draft {
            failedStep?.draftOnly = draft
            var fields:[String:Any] = ["name":tool,"budget":recovery.remainingDrafts,
                "requestID":model.activeRequest?.id.uuidString ?? ""]
            if let card = failedStep?.cardDraft {
                fields["revision"] = card.target.revision
                fields["stage"] = card.applied ? "validation" : "patch"
                fields["reasonCode"] = (error as? ToolArgumentError)?.reasonCode
            }
            Diagnostics.record("draft_revision",fields)
        } else if novel {
            Diagnostics.record("independent_observation",["name":tool,"remaining":recovery.remainingExploration])
        } else {
            throw RecoveryLimit(tool: tool, cause: error)
        }
        var earlierDenial = false
        if let acquisition {
            if let status = acquisition.accessStatus {
                earlierDenial = model.siteMemory.hint(url: acquisition.url, profile: nil) != nil
                let owner = model.activeRequest?.owner?.id ?? model.requestCardID ?? activeTaskID
                model.siteMemory.recordAPI(url: acquisition.url, status: status, taskID: owner)
            }
            recovery.sourceFailed(acquisition)
        }
        let definitionIssue = Self.definitionRejected(error)
        recovery.repairingBinding = (error as? ToolArgumentError)?.path == "$.goal"
        recovery.lastDefinitionIssue = definitionIssue ? String(error.localizedDescription.prefix(480)) : nil
        let attempt = recovery.record(tool, arguments, definitionIssue: definitionIssue)
        if definitionIssue {
            model.activity = model.userText("正在调整方案…", "Adjusting the approach…")
            if let draft {
                if let card = failedStep?.cardDraft {
                    let result = card.applied ? "Candidate retained. Use the observed failure to fix the implementation or its test. Preserve the evidence for every required effect." : "Patch discarded. Correct the literal or replace the section."
                    return "\(result) \(recovery.remainingDrafts) revisions left. Keep the target, inputs and required behavior."
                }
                let scope = if case .field(let field) = draft { "Change only \(field)." } else { "Revise the definition without weakening the required checks." }
                return "The isolated check rejected this draft before publication. \(scope) Preserve the target, inputs and required behavior. Use the observed failure to correct the cause. Do not repeat a rejected proposal. You can submit up to \(recovery.remainingDrafts) more versions."
            }
            return "The proposed definition was rejected before publication. Preserve verified data and source identity. Fix the field or choose another implementation that satisfies the entire request."
        }
        if acquisition == nil {
            model.activity = model.userText("正在重新核对这一步…", "Checking this step again…")
            return failedStep == nil ? "This method did not deliver. Choose an independent feasible path with the available tools, preserve verified work and the requested destination. Never resend an uncertain operation." :
                "Preserve verified work. Repair the cause or switch methods without reducing the requested outcome."
        }
        failedStep = nil
        model.activity = model.userText("正在换一种方法…", "Trying another approach…")
        if acquisition != nil {
            loadedToolFamilies.formUnion(["data", "reading", "source_lookup"])
            Diagnostics.record("recovery_switch", ["name": tool, "attempt": attempt, "category": "source", "requestID": model.activeRequest?.id.uuidString ?? ""])
            return (earlierDenial ? "The same route was denied previously. " : "") + "No usable source was obtained. Preserve verified work, the intended destination and required interactions. Consider independent methods only within the original scope. When the permitted evidence is exhausted, report the blocker or ask for a specific missing user decision."
        }
        throw RecoveryLimit(tool: tool, cause: error)
    }
}

struct RecoveryLimit: Error {
    let tool: String
    let cause: Error
}

@MainActor
final class DefinitionChecks: TaskCodeExecuting {
    let worker: TaskCodeRuntime
    var successes: [String: [String: Any]] = [:]
    init(_ worker: TaskCodeRuntime) { self.worker = worker }
    func run(code: String, input: [String: Any], state: [String: String]) async throws -> [String: Any] {
        try await worker.run(code: code, input: input, state: state)
    }
    func run(code: String, input: [String: Any], state: [String: String], declaredInputs: [String]) async throws -> [String: Any] {
        let signature = JSONText.encode(["code": code, "input": input, "state": state, "fields": declaredInputs.sorted()])
        if let receipt = successes[signature] { return receipt }
        let output = try await worker.run(code: code, input: input, state: state, declaredInputs: declaredInputs)
        if successes.count < 32 { successes[signature] = output }
        return output
    }
}
