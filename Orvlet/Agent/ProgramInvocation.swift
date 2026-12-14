import Foundation

/// A caller binds an exact operation. A program can select the binding, never expand its authority.
struct ProgramInvocation: Codable, Equatable, Sendable {
    #if DEBUG
    @MainActor static var observeForCheck: ((AgentToolName,Bool)->Void)?
    #endif
    let id: String
    let tool: String
    let from: String?
    let goal: Int?
    private let arguments: [String:Value]

    private enum Value: Codable, Equatable, Sendable {
        case null, bool(Bool), number(Decimal), text(String), array([Value]), object([String:Value])

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if value.decodeNil() { self = .null }
            else if let flag = try? value.decode(Bool.self) { self = .bool(flag) }
            else if let text = try? value.decode(String.self) { self = .text(text) }
            else if let number = try? value.decode(Decimal.self) { self = .number(number) }
            else if let items = try? value.decode([Value].self) { self = .array(items) }
            else { self = .object(try value.decode([String:Value].self)) }
        }

        func encode(to encoder: Encoder) throws {
            var out = encoder.singleValueContainer()
            switch self {
            case .null: try out.encodeNil()
            case .bool(let flag): try out.encode(flag)
            case .number(let number): try out.encode(number)
            case .text(let text): try out.encode(text)
            case .array(let array): try out.encode(array)
            case .object(let object): try out.encode(object)
            }
        }
    }

    func object() throws -> [String:Any] {
        guard let value = try JSONSerialization.jsonObject(with:JSONEncoder().encode(self)) as? [String:Any] else {
            throw PipelineFailure.interpretation
        }
        return value
    }

    @MainActor static var schema: [String:Any] {
        let tools = AgentToolName.allCases.filter { $0.capability.programAccess != nil }.map(\.rawValue)
        let transfers = AgentToolName.allCases.compactMap { tool -> String? in
            let capability = tool.capability
            var guide = [String]()
            if let output = capability.export { guide.append("offers " + output.kind.rawValue + " from " + output.rows) }
            if let input = capability.selection { guide.append("accepts " + input.kind.rawValue + " as " + input.parameter) }
            return guide.isEmpty ? nil : tool.rawValue + " " + guide.joined(separator:", ")
        }.joined(separator:". ")
        return ["type":"array","minItems":1,"maxItems":32,
            "description":"Bind operations for a synchronous JS program. Return {request:id,carry:anyJSON} to yield. The same code runs again with input.host={id,carry,result} or {id,carry,error}. Read input.host on resumption. Each id runs once. Return the normal final result when finished. Use from:<earlier id> to select returned rows with {request:id,select:[zero-based indexes],carry:...}. \(transfers). Do not supply that argument yourself. Project changes require a currently inspected result and explicit requested or confirmed authority. Background runs accept public reads only.",
            "items":["type":"object","additionalProperties":false,"required":["id","tool","arguments"],"properties":[
                "id":["type":"string","minLength":1,"maxLength":64],
                "tool":["type":"string","enum":tools] as [String:Any],
                "from":["type":"string","minLength":1],
                "goal":["type":"integer","minimum":0,"description":"For a delegated write only, bind its matching declared project goal here. Omit delivery metadata inside arguments."] as [String:Any],
                "arguments":["type":"object","description":"Exact arguments for the selected operation, without completion or goal fields."]]] as [String:Any]]
    }

    @MainActor static func validateBackground(_ calls:[ProgramInvocation]) throws {
        _ = try bindings(calls.map { try $0.object() }, background:true)
    }

    struct Binding {
        let goal: Int?
        let tool: AgentToolName
        let arguments: [String:Any]
        let from: String?
    }

    @MainActor static func bindings(_ calls:[[String:Any]], background:Bool) throws -> [String:Binding] {
        guard !calls.isEmpty else { return [:] }
        try ToolContract.validate(calls,schema:schema,path:"$.hostCalls")
        var bound = [String:Binding]()
        for call in calls {
            guard let id = call["id"] as? String, bound[id] == nil,
                  let raw = call["tool"] as? String, let tool = AgentToolName(rawValue:raw),
                  let access = tool.capability.programAccess, !background || access == .publicRead,
                  var arguments = call["arguments"] as? [String:Any],
                  arguments["hostCalls"] == nil, arguments["complete"] == nil, arguments["goal"] == nil else {
                throw ToolArgumentError(path:"$.hostCalls",issue:"Bind distinct operation IDs within the caller's authority. Background programs can only request public reads.")
            }
            let goal = call["goal"] as? Int
            guard goal == nil || access == .projectAction else {
                throw ToolArgumentError(path:"$.hostCalls",issue:"Only delegated writes can bind a delivery.")
            }
            if let declaration = arguments["deliveries"] as? [Any], declaration.isEmpty { arguments["deliveries"] = nil }
            if access == .projectAction {
                guard let authority = arguments.removeValue(forKey:"authorization") as? String,
                      ["requested","confirmed"].contains(authority), arguments["resolution"] == nil else {
                    throw ToolArgumentError(path:"$.hostCalls",issue:"Project changes need authorization from this request and a fresh inspection.")
                }
            }
            let from = call["from"] as? String
            if let from {
                guard let source = bound[from], let selection = tool.capability.selection,
                      selection.kind == source.tool.capability.export?.kind, arguments[selection.parameter] == nil,
                      selection.conflicts.isDisjoint(with:arguments.keys) else {
                    throw ToolArgumentError(path:"$.hostCalls",issue:"Use a compatible preceding receipt and omit the bound parameter.")
                }
            } else { try ToolContract.validate(raw,arguments) }
            bound[id] = Binding(goal:goal,tool:tool,arguments:arguments,from:from)
        }
        return bound
    }
}

extension AgentController {
    @MainActor func runBoundProgram(code:String, worker:RequestObservations.WorkerInput, state:[String:String],
                                     calls:[[String:Any]], document:Bool = false, dependencies:[ProgramDependency] = [],
                                     isCurrent:@escaping @MainActor () -> Bool = { true }) async throws -> [String:Any] {
        let revision = steeringRevision, ledger = executionLedger
        let background = !nativeRequestActive
        var remaining = try ProgramInvocation.bindings(calls,background:background)
        let versionsUsed = ToolExecutionScope.current?.programVersions ?? []
        if document, (worker.values["files"] as? [String:String])?.isEmpty == false,
           remaining.values.contains(where:{ $0.tool.capability.programAccess == .publicRead }) {
            throw ToolArgumentError(path:"$.hostCalls",issue:"Fetch public inputs before binding private documents. Local data cannot select outgoing requests.")
        }
        var input = worker
        guard calls.isEmpty || input.values["host"] == nil else {
            throw ToolArgumentError(path:"$.hostCalls",issue:"input.host is reserved for host responses.")
        }
        func current() throws {
            try Task.checkCancellation()
            try model.work.requirePrograms(versionsUsed)
            guard revision == steeringRevision, ledger === executionLedger, background == !nativeRequestActive, isCurrent() else { throw CancellationError() }
        }
        let versions = ledger.observedRevisions
        var receipts = [String:(AgentToolName.Export, [[String:Any]])]()
        while true {
            try current()
            let output = document
                ? try await model.taskCode.document(code:code,input:input.values,requiredReads:input.requiredReads)
                : try await model.taskCode.calculate(code:code,input:input,state:state,dependencies:dependencies)
            try current()
            guard !calls.isEmpty, let request = output["request"] else { return output }
            guard let id = request as? String, let binding = remaining.removeValue(forKey:id),
                  output.keys.allSatisfy({ $0 == "request" || $0 == "carry" || ($0 == "select" && binding.from != nil) }) else {
                throw ToolArgumentError(path:"$.hostCalls",issue:"Choose one unused bound ID. Return only request and optional carry, or finish with a normal result.")
            }
            let tool = binding.tool
            var arguments = binding.arguments
            if let from = binding.from, let selection = tool.capability.selection {
                guard let indexes = output["select"] as? [Int], !indexes.isEmpty,
                      let (offer,rows) = receipts[from], offer.kind == selection.kind, Set(indexes).count == indexes.count else {
                    throw ToolArgumentError(path:"$.hostCalls",issue:"Select distinct rows of a successful receipt.")
                }
                arguments[selection.parameter] = try indexes.map { index -> String in
                    guard rows.indices.contains(index), rows[index]["error"] == nil, let value = rows[index][offer.key] as? String else {
                        throw ToolArgumentError(path:"$.hostCalls",issue:"Invalid receipt row.")
                    }
                    if let key = offer.version {
                        guard let target = UUID(uuidString:value), let revision = rows[index][key] as? Int,
                              model.work.artifact(target)?.revision == revision else { throw PipelineFailure.targetUnavailable }
                    }
                    return value
                }
            }
            if tool.capability.programAccess == .projectAction {
                guard !document, hasHumanInstruction, RequestRun.current?.agent === self,
                      ledger.deliveries.isEmpty || binding.goal.flatMap({ ledger.deliveries.indices.contains($0) ? ledger.deliveries[$0].binding : nil }) != nil,
                      let raw = arguments["result"] as? String, let target = UUID(uuidString:raw),
                      let revision = versions[target], let item = model.work.artifact(target), item.revision == revision,
                      let action = arguments["action"] as? String, item.native == nil, item.definition.privateState != true,
                      let operation = item.definition.actions.first(where:{ $0.id == action }),
                      operation.kind == .code, operation.folder == nil else {
                    throw ToolArgumentError(path:"$.hostCalls",issue:"Inspect the exact current project before delegating an operation. No operation issued.")
                }
            }
            var response:[String:Any] = ["id":id]
            response["carry"] = output["carry"]
            let action = try prepareAction(tool.rawValue,arguments,goal:binding.goal)
            do {
                let reply = try await execute(action,moreStepsInBatch:true)
                try current()
                guard reply["superseded"] as? Bool != true else { throw CancellationError() }
                if let offer = tool.capability.export, remaining.values.contains(where:{ $0.from == id }),
                   let rows = reply[offer.rows] as? [[String:Any]] {
                    receipts[id] = (offer,rows)
                }
                #if DEBUG
                ProgramInvocation.observeForCheck?(tool,binding.from != nil)
                #endif
                response["result"] = reply
            } catch is CancellationError { throw CancellationError() }
            catch let error as URLError where error.code == .timedOut { throw error }
            catch {
                try current()
                guard !tool.capability.writes(arguments), !(error is EffectUnconfirmed) else { throw error }
                response["error"] = String(error.localizedDescription.prefix(512))
            }
            input.values["host"] = response
            input.requiredReads = Array(Set(worker.requiredReads + ["host"]))
        }
    }
}
