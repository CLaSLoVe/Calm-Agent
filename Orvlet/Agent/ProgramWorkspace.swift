import Foundation

@MainActor
final class ProgramWorkspace {
    typealias Object = [String:Any]
    // The saved definition is the baseline for partial edits. Live state,
    // resources and undo stay out of the draft and its repair context.
    struct CardDraft {
        let request: UUID
        let view: UUID
        let target: DeliveryGoal.Binding
        let baseline: CardProgram
        private(set) var version = String(UUID().uuidString.prefix(12))
        private(set) var sections: [String:String]
        private(set) var parent: [String:String]?
        private(set) var applied = false
        private var failedCheck: (index: Int, step: CardProgram.Check, reason: String?)?

        init(request: UUID, view: UUID, target: DeliveryGoal.Binding, program: CardProgram) {
            self.request = request
            self.view = view
            self.target = target
            self.baseline = program.editBase
            self.sections = program.sections
        }

        @MainActor func verifyTarget(agent: AgentController) throws {
            guard request == agent.executionLedger.conflictScope, agent.presentationDestination() == view,
                  let current = agent.model.work.view(view), current.selected == target.artifact,
                  current.closed != true, current.layout == .single,
                  agent.model.work.completionRevision(for:target.artifact,since:target.revision) != nil else {
                throw ToolArgumentError(path:"$.goal",issue:"The project or its saved program changed. The draft was not applied.",reasonCode:"project_version_changed")
            }
        }

        @MainActor func verify(_ token: String, agent: AgentController) throws {
            try verifyTarget(agent:agent)
            guard token == version else { throw Self.stale }
        }

        static var stale: ToolArgumentError {
            ToolArgumentError(path:"$.appEdit.base",issue:"Use the current draft ID for this project and request.",reasonCode:"stale_draft")
        }

        mutating func begin(amending: Bool) -> [String:String] {
            applied = false
            failedCheck = nil
            let basis = amending ? parent ?? sections : sections
            parent = basis
            return basis
        }

        mutating func accept(_ candidate: [String:String]) {
            sections = candidate
            version = String(UUID().uuidString.prefix(12))
            applied = true
        }

        mutating func recordFailure(at index: Int, step: CardProgram.Check, reason: String?) {
            if applied { failedCheck = (index, step, reason) }
        }

        // Offsets refer to characters. Provide a small, inspectable diff even
        // when a change replaces most of a long, single-line script.
        @MainActor var summary: Object {
            var diff = [Object]()
            let published = baseline.sections
            for part in CardProgram.editableParts {
                guard let body = sections[part], body != published[part] else { continue }
                let old = published[part] ?? ""
                let start = body.commonPrefix(with:old,options:.literal).count
                var end = 0
                for (a,b) in zip(old.dropFirst(start).reversed(),body.dropFirst(start).reversed()) {
                    guard a == b else { break }
                    end += 1
                }
                var change:Object = ["part":part,"offset":start,"removed":old.count-start-end,"inserted":body.count-start-end]
                if Self.canRead(body) {
                    change["near"] = String(body.dropFirst(max(0,start-48)).prefix(180))
                }
                diff.append(change)
            }
            return ["base":version,"savedRevision":target.revision,"appliedToDraft":applied,"changesFromSaved":diff]
        }

        @MainActor private static func canRead(_ body:String) -> Bool {
            !body.localizedCaseInsensitiveContains("data:") && !JevRequestTriage.containsSensitiveText(body)
        }

        // Keep automatic context within a single small read. Check the original
        // strings before JSON escaping can obscure a URL or local path.
        @MainActor static func canInline(_ sections: [String:String]) -> Bool {
            sections.values.reduce(0) { $0 + $1.utf8.count } <= 8192 &&
                sections.values.allSatisfy { canRead($0) }
        }

        @MainActor func repairContext(agent: AgentController) -> Object {
            var result = summary
            guard (try? verifyTarget(agent: agent)) != nil else { return result }
            if Self.canInline(sections) { result["sections"] = sections }
            if let (index, step, reason) = failedCheck {
                var info: Object = ["path":CardProgram.editPath("$.app.checks[\(index)]")]
                info["reason"] = reason
                // Large calls are compacted out of history. Retain the shape
                // of this step without its fixture, copied bytes or live data.
                if let data = try? JSONEncoder().encode(step),
                   let fields = try? JSONSerialization.jsonObject(with:data) as? Object {
                    info["fields"] = fields.keys.sorted()
                }
                for (key, value) in [("selector",step.selector), ("resultSelector",step.resultSelector),
                                     ("copiedFrom",step.copiedFrom), ("goal",step.goal)] {
                    if let value, value.utf8.count <= 160, Self.canRead(value) { info[key] = value }
                }
                result["failedCheck"] = info
            }
            return result
        }

        static let readSchema: Object = ["type":"object","required":["base","part"],"properties":[
            "base":["type":"string"],"part":["type":"string","enum":CardProgram.editableParts] as Object,
            "find":["type":"string","minLength":1,"maxLength":256] as Object,
            "offset":["type":"integer","minimum":0] as Object
        ] as Object]

        @MainActor func inspect(_ args: Object, agent: AgentController) throws -> Object {
            try verify(args["base"] as? String ?? "",agent:agent)
            guard let part = args["part"] as? String, let body = sections[part] else {
                return ["base":version,"exists":false]
            }
            var start = args["offset"] as? Int ?? 0
            guard start >= 0, start <= body.count, Self.canRead(body) else {
                return ["base":version,"available":false]
            }
            var result:Object = ["base":version,"part":part,"length":body.count]
            if let find = args["find"] as? String {
                let lower = body.index(body.startIndex,offsetBy:start)
                guard let range = body.range(of:find,options:.literal,range:lower..<body.endIndex) else {
                    result["found"] = false
                    return result
                }
                let match = body.distance(from:body.startIndex,to:range.lowerBound)
                result["match"] = match
                start = max(0,match-160)
            }
            result["offset"] = start
            result["source"] = String(body.dropFirst(start).prefix(960))
            return result
        }
    }

    private struct Draft {
        let code: String
        let cases: [Object]
        let passed: Bool
        let bound: Bool
    }
    private var drafts = [String:Draft]()
    var hasDrafts: Bool { !drafts.isEmpty }

    func continued() -> ProgramWorkspace {
        let copy = ProgramWorkspace()
        copy.drafts = drafts.filter { !$0.value.bound }
        return copy
    }

    var index: [[String: Any]] {
        drafts.keys.sorted().compactMap { key in
            guard let draft = drafts[key] else { return nil }
            return ["base": key, "passed": draft.passed, "codePreview": String(draft.code.prefix(512))]
        }
    }

    static let tool = ToolSchema.function("develop", """
        Write and run a private JavaScript function body, inspect observed outputs, errors and console, then revise. No publication, side effects or completion. Use input and state, return a JSON object. No DOM, network, files, shell or secrets. Start with code and representative cases. Each case supplies input, optional string state and expected JSON fields. Observation bindings are shared across cases. For revisions use base with replacement code or an exact find/replace edit. Prior cases rerun by default. Each call is one iteration. Inspect the result before the next step. On success use the returned program:… string as the code field in run_code, write_document, workspace_files or a present_ui code action or workflow transform step. For a transform use input.text and return {state:{text:...}}. Final tools still validate and run against real inputs. For documents test with synthetic input.files or input.sources and return {content:string}. For cards return {state:{...}}. Never publish a fixture.
        """, [
            "code":["type":"string","maxLength":32768], "base":["type":"string"],
            "find":["type":"string"], "replace":["type":"string"],
            "cases":["type":"array","minItems":1,"maxItems":4,"items":[
                "type":"object","properties":["input":["type":"object"],
                    "state":["type":"object","additionalProperties":["type":"string"]],
                    "expected":["type":"object"]],"required":["input"]] as Object] as Object,
            "bindings":RequestObservations.bindingSchema,
            "resultBindings":ResultBinding.schema,"runBindings":RequestObservations.runBindingSchema
        ])

    var inspected = Set<String>()

    func lookup(_ token:String, in work:WorkRepository) throws -> ProgramLibrary {
        guard inspected.contains(token), let saved = work.program(token) else {
            throw ToolArgumentError(path:"$.program",issue:"Inspect program_library and use an exact current handle.")
        }
        return saved
    }

    func definition(_ handle:String) throws -> ProgramLibrary.Definition {
        guard let draft = drafts[handle], draft.passed, !draft.bound,
              !JevRequestTriage.containsSensitiveText(draft.code) else {
            throw ToolArgumentError(path:"$.draft",issue:"Save a passing pure function without bound data or sensitive literals.")
        }
        let checks = draft.cases.compactMap { $0["expected"] as? Object }.filter { !$0.isEmpty }
        guard !checks.isEmpty else { throw ToolArgumentError(path:"$.draft",issue:"Test expected output fields before saving.") }
        let inputs = draft.cases.compactMap { $0["input"] as? Object }
        return .init(code:draft.code,inputs:Set(inputs.flatMap { $0.keys }).sorted(),
                     outputs:Set(checks.flatMap { $0.keys }).sorted(),checks:checks.count,digest:SavedMethod.digest(draft.code))
    }

    func resolve(_ name: String, _ arguments: Object, library:WorkRepository? = nil,
                 using observe:(String)->Void = { _ in }) throws -> Object {
        func bind(_ object: Object, path: String) throws -> Object {
            guard let token = object["code"] as? String, token.hasPrefix("program:") else { return object }
            var result = object
            if let library, drafts[token] == nil {
                let entry = try lookup(token,in:library)
                observe(token)
                result["code"] = entry.history.last?.code
                return result
            }
            guard let draft = drafts[token], draft.passed else {
                throw ToolArgumentError(path:path, issue:"Use the exact passing program handle from this request")
            }
            Diagnostics.record("program_bound", ["name":name])
            result["code"] = draft.code
            return result
        }
        switch name {
        case "run_code", "write_document", "workspace_files": return try bind(arguments,path:"$.code")
        case "present_ui":
            var result = arguments
            if let actions = arguments["actions"] as? [Object] {
                var checks = arguments["checks"] as? [Object] ?? []
                let form = arguments["form"] as? Object
                let fields = Set((form?["inputs"] as? [Object])?.compactMap { $0["key"] as? String } ?? (arguments["fields"] as? [String] ?? []))
                for action in actions {
                    guard let id = action["id"] as? String, action["kind"] as? String == "code",
                          let token = action["code"] as? String, let draft = drafts[token], draft.passed, !draft.bound,
                          !checks.contains(where:{ $0["action"] as? String == id }) else { continue }
                    for sample in draft.cases where checks.count < 12 {
                        guard let input = sample["input"] as? [String:String], Set(input.keys).isSubset(of:fields),
                              (sample["state"] as? Object ?? [:]).isEmpty,
                              let declared = sample["expected"] as? Object, Set(declared.keys) == ["state"],
                              let expected = declared["state"] as? [String:String], !expected.isEmpty else { continue }
                        checks.append(["action":id,"input":input,"expected":expected])
                    }
                }
                if !checks.isEmpty { result["checks"] = checks }
                result["actions"] = try actions.enumerated().map { index, action in
                    try bind(action,path:"$.actions[\(index)].code")
                }
            }
            if var runtime = arguments["runtime"] as? Object, let refresh = runtime["refresh"] as? Object {
                runtime["refresh"] = try bind(refresh,path:"$.runtime.refresh.code")
                result["runtime"] = runtime
            }
            if var workflow = arguments["workflow"] as? Object, let steps = workflow["steps"] as? [Object] {
                workflow["steps"] = try steps.enumerated().map { index, step in
                    try bind(step, path: "$.workflow.steps[\(index)].code")
                }
                result["workflow"] = workflow
            }
            return result
        default: return arguments
        }
    }

    private static func matches(_ expected: Any, _ actual: Any?) -> Bool {
        guard let actual else { return false }
        if let fields = expected as? Object, let output = actual as? Object {
            return fields.allSatisfy { matches($0.value, output[$0.key]) }
        }
        return JSONText.encode(expected) == JSONText.encode(actual)
    }

    func develop(_ args: Object, bindings: RequestObservations.WorkerInput, worker: TaskCodeRuntime) async throws -> Object {
        let base = (args["base"] as? String).flatMap { drafts[$0] }
        if args["base"] != nil && base == nil { return ["status":"unknown base","next":"Supply a complete function body."] }
        var code = args["code"] as? String ?? base?.code ?? ""
        if args["find"] != nil || args["replace"] != nil {
            guard base != nil, args["code"] == nil, let find = args["find"] as? String, !find.isEmpty,
                  let replacement = args["replace"] as? String, let range = code.range(of:find,options:.literal),
                  code[range.upperBound...].range(of:find,options:.literal) == nil else {
                return ["status":"edit requires a unique exact match in base","next":"Send replacement code with base."]
            }
            code.replaceSubrange(range,with:replacement)
        }
        let cases = args["cases"] as? [Object] ?? base?.cases ?? [["input":Object()]]
        guard !code.isEmpty, code.utf8.count <= 32768, (1...4).contains(cases.count),
              JSONText.encode(cases).utf8.count <= 65536 else {
            return ["status":"invalid draft","next":"Use up to 32 KiB of code and 1–4 cases totaling at most 64 KiB."]
        }
        if let prior = drafts.first(where: { !$0.value.bound && $0.value.code == code && JSONText.encode($0.value.cases) == JSONText.encode(cases) }),
           bindings.values.isEmpty {
            if prior.value.passed { return ["status":"unchanged","base":prior.key,"passed":true,"program":prior.key,"published":false] }
            return ["status":"unchanged","base":prior.key,"passed":false,"next":"Change the code or inputs before running again."]
        }
        let id = "program:" + UUID().uuidString
        var reports = [Object]()
        var passed = true
        for sample in cases {
            try Task.checkCancellation()
            var input = bindings
            for (key,value) in sample["input"] as? Object ?? [:] {
                guard input.values[key] == nil else { return ["status":"case input shadows a binding","field":key] }
                input.values[key] = value
            }
            var report = Object()
            do {
                let response = try await worker.preview(code:code,input:input,state:sample["state"] as? [String:String] ?? [:])
                try Task.checkCancellation()
                let actual = response["output"] as? Object
                if let error = response["error"] { report["error"] = error }
                if let actual {
                    let json = JSONText.encode(actual)
                    if json.utf8.count <= 4096 { report["actual"] = actual }
                    else {
                        report["truncated"] = true
                        report["preview"] = String(decoding:json.utf8.prefix(4096),as:UTF8.self)
                    }
                }
                report["console"] = response["console"]
                let ok = actual != nil && Self.matches(sample["expected"] ?? Object(),actual)
                report["passed"] = ok
                passed = passed && ok
            } catch is CancellationError { throw CancellationError() }
            catch {
                report["error"] = String(error.localizedDescription.prefix(480))
                report["passed"] = false
                passed = false
            }
            reports.append(report)
        }
        try Task.checkCancellation()
        drafts[id] = Draft(code:code,cases:cases,passed:passed,bound:!bindings.values.isEmpty)
        var reply: Object = ["base":id,"passed":passed,"observations":reports,"published":false]
        Diagnostics.record("program_revision", ["stage":passed ? "passed" : "revise", "revision":drafts.count, "candidateCount":reports.count])
        if passed { reply["program"] = id }
        return reply
    }
}
