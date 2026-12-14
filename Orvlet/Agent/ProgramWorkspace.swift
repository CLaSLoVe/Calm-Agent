import Foundation

@MainActor
final class ProgramWorkspace {
    typealias Object = [String:Any]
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
