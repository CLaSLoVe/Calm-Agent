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
    let links:[ProgramLink]?
    private let sample:[String:Value]?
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
            if let evidence = capability.delegatedEvidence { guide.append("can verify " + evidence.rawValue + " on a write") }
            if let output = capability.export { guide.append("offers " + output.kind.rawValue + " from " + output.rows) }
            if let input = capability.selection { guide.append("accepts " + input.kind.rawValue + " as " + input.parameter) }
            return guide.isEmpty ? nil : tool.rawValue + " " + guide.joined(separator:", ")
        }.joined(separator:". ")
        return ["type":"array","minItems":1,"maxItems":32,
            "description":"Bind operations for JS or Python. Return {request:id,carry:anyJSON,data:optionalObject} to yield, or print that object as JSON in Python. Resume with input.host (Python inputs.get('host'))={id,carry,result} or {id,carry,error}. Read host on resumption. HTTP response text is also parsed as body for JSON. Keep arguments fixed. Bind links to feed specific fields from inputs, data or earlier receipts. Operations that send data or modify objects require current authority. Each id runs once. Return the normal final result when finished. Use from:<earlier id> to select returned rows with {request:id,select:[zero-based indexes],carry:...}. \(transfers). Do not supply that argument yourself. Project changes require a currently inspected result and explicit requested or confirmed authority. Background runs accept public reads only.",
            "items":["type":"object","additionalProperties":false,"required":["id","tool","arguments"],"properties":[
                "id":["type":"string","minLength":1,"maxLength":64],
                "tool":["type":"string","enum":tools] as [String:Any],
                "from":["type":"string","minLength":1],
                "links":ProgramLink.schema,
                "sample":["type":"object","description":"For saved card actions only. Fictional result used exclusively by isolated interaction checks. Never include real private data."],
                "goal":["type":"integer","minimum":0,"description":"Bind a matching declared delivery to the delegated write, e.g. saveResources for a named file. Omit delivery metadata inside arguments."] as [String:Any],
                "arguments":["type":"object","description":"Exact arguments for the selected operation, without completion or goal fields."]]] as [String:Any]]
    }

    @MainActor static var cardSchema:[String:Any] {
        var value = schema
        var items = value["items"] as! [String:Any]
        var props = items["properties"] as! [String:Any]
        let tools = AgentToolName.allCases.filter {
            $0.capability.programAccess == .reviewed || $0.capability.programAccess == .publicRead
        }.map(\.rawValue)
        props["tool"] = ["type":"string","enum":tools] as [String:Any]
        props["goal"] = nil
        items["properties"] = props
        items["required"] = ["id","tool","arguments","sample"]
        value["items"] = items
        value["description"] = "For a user-clicked code action only. Provide a fictional sample result per call. Omit authorization, goal, private inputs and automatic triggers. Each real transfer is reviewed separately. " + (value["description"] as? String ?? "")
        return value
    }

    @MainActor static func validateBackground(_ calls:[ProgramInvocation]) throws {
        _ = try bindings(calls.map { try $0.object() }, background:true)
    }

    struct Binding {
        let goal: Int?
        let tool: AgentToolName
        let arguments: [String:Any]
        let from: String?
        let links:[ProgramLink]
        let sample:[String:Any]?
    }

    @MainActor static func bindings(_ calls:[[String:Any]], background:Bool, card:Bool = false) throws -> [String:Binding] {
        guard !calls.isEmpty else { return [:] }
        try ToolContract.validate(calls,schema:schema,path:"$.hostCalls")
        var bound = [String:Binding]()
        for call in calls {
            guard let id = call["id"] as? String, bound[id] == nil,
                  let raw = call["tool"] as? String, let tool = AgentToolName(rawValue:raw),
                  let access = tool.capability.programAccess, !background || access == .publicRead,
                  !card || access == .reviewed || access == .publicRead,
                  var arguments = call["arguments"] as? [String:Any],
                  arguments["hostCalls"] == nil, arguments["complete"] == nil, arguments["goal"] == nil,
                  arguments["additionalGoals"] == nil, arguments["replyToTurn"] == nil else {
                throw ToolArgumentError(path:"$.hostCalls",issue:"Bind distinct operation IDs within the caller's authority. Background programs can only request public reads.")
            }
            let goal = call["goal"] as? Int
            guard goal == nil || (!card && !background && tool.capability.delegatedEvidence != nil) else {
                throw ToolArgumentError(path:"$.hostCalls",issue:"Only delegated writes can bind a delivery.")
            }
            if let declaration = arguments["deliveries"] as? [Any], declaration.isEmpty { arguments["deliveries"] = nil }
            let links = try JSONDecoder().decode([ProgramLink].self,from:JSONSerialization.data(withJSONObject:call["links"] ?? []))
            let sample = call["sample"] as? [String:Any]
            guard arguments["deliveries"] == nil, !background || links.isEmpty,
                  card == (sample != nil), !card || arguments["authorization"] == nil else {
                throw ToolArgumentError(path:"$.hostCalls",issue:"Saved actions need fictional sample receipts and cannot carry authorizations. No nested deliveries or background transfers.")
            }
            if card {
                // A fresh gesture can propose the call. Its actual data still
                // goes through non-remembered review on each execution.
                if tool.capability.access == .humanInstruction { arguments["authorization"] = "requested" }
                guard arguments["listServices"] == nil, tool != .discoverTools || arguments["server"] != nil else {
                    throw ToolArgumentError(path:"$.hostCalls",issue:"Bind a specific service. A stored action cannot enumerate user settings.")
                }
            }
            for link in links {
                try link.check(tool,arguments:arguments,previous:bound[link.source]?.tool)
            }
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
            } else if links.isEmpty { try ToolContract.validate(raw,arguments) }
            bound[id] = Binding(goal:goal,tool:tool,arguments:arguments,from:from,links:links,sample:sample)
        }
        return bound
    }

    typealias Worker = RequestObservations.WorkerInput
    typealias Object = [String:Any]

    /// The same continuation contract drives JS, documents, Python and checked
    /// card actions. A dry run supplies only fictional receipts to this loop.
    @MainActor static func drive(worker:Worker, bindings:[String:Binding],
                                 current:() throws -> Void, revision:(UUID) -> Int?,
                                 step:(Worker) async throws -> Object,
                                 invoke:(Binding,Object) async throws -> Object) async throws -> Object {
        var remaining = bindings
        guard remaining.isEmpty || worker.values["host"] == nil else {
            throw ToolArgumentError(path:"$.hostCalls",issue:"input.host is reserved for host responses.")
        }
        var input = worker
        var receipts = [String:Object]()
        while true {
            try current()
            let output = try await step(input)
            try current()
            guard !bindings.isEmpty, let request = output["request"] else { return output }
            guard let id = request as? String, let binding = remaining.removeValue(forKey:id),
                  output.keys.allSatisfy({ $0 == "request" || $0 == "carry" || ($0 == "select" && binding.from != nil) ||
                    ($0 == "data" && binding.links.contains(where:{ $0.source == "data" })) }) else {
                throw ToolArgumentError(path:"$.hostCalls",issue:"Request one unused binding. Supply only its declared data, selection and optional carry, or finish with a normal result.")
            }
            let tool = binding.tool
            var arguments = binding.arguments
            if let from = binding.from, let selection = tool.capability.selection {
                guard let indexes = output["select"] as? [Int], !indexes.isEmpty,
                      let offer = bindings[from]?.tool.capability.export, offer.kind == selection.kind,
                      let rows = receipts[from]?[offer.rows] as? [Object], Set(indexes).count == indexes.count else {
                    throw ToolArgumentError(path:"$.hostCalls",issue:"Select distinct rows of a successful receipt.")
                }
                arguments[selection.parameter] = try indexes.map { index -> String in
                    guard rows.indices.contains(index), rows[index]["error"] == nil, let value = rows[index][offer.key] as? String else {
                        throw ToolArgumentError(path:"$.hostCalls",issue:"Invalid receipt row.")
                    }
                    if let key = offer.version {
                        guard let target = UUID(uuidString:value), let reported = rows[index][key] as? Int,
                              revision(target) == reported else { throw PipelineFailure.targetUnavailable }
                    }
                    return value
                }
            }
            for link in binding.links {
                try link.apply(to:&arguments,input:worker.values,data:output["data"],receipts:receipts)
            }
            try ToolContract.validate(tool.rawValue,arguments)
            var response = try await invoke(binding,arguments)
            try current()
            if let result = response["result"] as? Object {
                guard result["superseded"] as? Bool != true else { throw CancellationError() }
                if remaining.values.contains(where:{ $0.from == id || $0.links.contains(where:{ $0.source == id }) }) {
                    receipts[id] = result
                }
            }
            response["id"] = id
            response["carry"] = output["carry"]
            input.values["host"] = response
            input.requiredReads = Array(Set(worker.requiredReads + ["host"]))
        }
    }
}

extension AgentController {
    @MainActor func runBoundProgram(code:String, worker:RequestObservations.WorkerInput, state:[String:String],
                                     calls:[[String:Any]], document:Bool = false, dependencies:[ProgramDependency] = [],
                                     cardPurpose:String? = nil,
                                     isCurrent:@escaping @MainActor () -> Bool = { true }) async throws -> [String:Any] {
        try await runHostProgram(worker:worker,calls:calls,document:document,cardPurpose:cardPurpose,isCurrent:isCurrent) { input in
            if document {
                return try await self.model.taskCode.document(code:code,input:input.values,requiredReads:input.requiredReads)
            }
            return try await self.model.taskCode.calculate(code:code,input:input,state:state,dependencies:dependencies)
        }
    }

    @MainActor private func reviewPublicCall(_ tool:AgentToolName, arguments:[String:Any]) async throws {
        let body = try JSONSerialization.data(withJSONObject:arguments,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
        let target = arguments["provider"] as? String ?? model.userText("公开网页","Public web")
        let review = OperationReview("Web",impact:.sensitive,target:target,operation:tool.rawValue,payload:body)
        try await review.authorize(model,alert:{
            OperationReview.preview(self.model,title:self.model.userText("允许这次网络请求？","Allow this web request?"),
                detail:target,contents:String(decoding:body,as:UTF8.self))
        })
    }

    @MainActor func runHostProgram(worker:ProgramInvocation.Worker, calls:[[String:Any]],
                                    document:Bool = false, cardPurpose:String? = nil,
                                    isCurrent:@escaping @MainActor () -> Bool = { true },
                                    step:(ProgramInvocation.Worker) async throws -> [String:Any]) async throws -> [String:Any] {
        let revision = steeringRevision, ledger = executionLedger
        let background = !nativeRequestActive
        let bindings = try ProgramInvocation.bindings(calls,background:background,card:cardPurpose != nil)
        let versionsUsed = ToolExecutionScope.current?.programVersions ?? []
        if document, (worker.values["files"] as? [String:String])?.isEmpty == false,
           bindings.values.contains(where:{ $0.tool.capability.programAccess != .localRead }) {
            throw ToolArgumentError(path:"$.hostCalls",issue:"Resolve external inputs before binding private documents. Local data cannot select outgoing requests.")
        }
        let versions = ledger.observedRevisions
        let current:@MainActor @Sendable () -> Bool = {
            revision == self.steeringRevision && ledger === self.executionLedger && background == !self.nativeRequestActive && isCurrent()
        }
        // A branch after a local observation can itself disclose information,
        // even when the chosen public URL was fixed at authoring time.
        let invocation = UUID()
        var privateInput = !background && (!worker.requiredReads.isEmpty || cardPurpose != nil)
        return try await ProgramInvocation.drive(worker:worker,bindings:bindings,current:{
            try Task.checkCancellation()
            try self.model.work.requirePrograms(versionsUsed)
            guard current() else { throw CancellationError() }
        },revision:{ self.model.work.artifact($0)?.revision },step:step) { binding, arguments in
            let tool = binding.tool
            var arguments = arguments
            if tool.capability.programAccess == .projectAction {
                guard !document, self.hasHumanInstruction, RequestRun.current?.agent === self,
                      ledger.deliveries.isEmpty || binding.goal.flatMap({ ledger.deliveries.indices.contains($0) ? ledger.deliveries[$0].binding : nil }) != nil,
                      let raw = arguments["result"] as? String, let target = UUID(uuidString:raw),
                      let revision = versions[target], let item = self.model.work.artifact(target), item.revision == revision,
                      let action = arguments["action"] as? String, item.native == nil, item.definition.privateState != true,
                      let operation = item.definition.actions.first(where:{ $0.id == action }),
                      operation.kind == .code || operation.workflow?.source == .field, operation.folder == nil else {
                    throw ToolArgumentError(path:"$.hostCalls",issue:"Inspect the exact current project before delegating an operation. No operation issued.")
                }
            }
            let context = ProgramAuthority.Context(purpose:cardPurpose ?? "Ferrila · " + tool.rawValue,
                freshConsent:privateInput || !binding.links.isEmpty, current:current, invocation:invocation)
            if tool.capability.programAccess != .publicRead { privateInput = true }
            return try await ProgramAuthority.$context.withValue(context) {
                try ProgramAuthority.check()
                if context.freshConsent, tool == .searchPublic, arguments["provider"] == nil {
                    let images = arguments["kind"] as? String == "images"
                    arguments["provider"] = SearchService.Configuration(self.model.preferences).selected(images).rawValue
                }
                let action = try self.prepareAction(tool.rawValue,arguments,goal:binding.goal)
                if context.freshConsent, tool.capability.programAccess == .publicRead,
                   !(tool == .readPublic && action.arguments["observation"] is String && action.arguments["urls"] == nil) {
                    try await self.reviewPublicCall(tool,arguments:action.arguments)
                }
                let operation = try HostOperation.resolve(tool,arguments:action.arguments,agent:self)
                if let index = binding.goal {
                    guard self.hasHumanInstruction, operation.writes, ledger.deliveries.indices.contains(index),
                          ledger.deliveries[index].evidence == tool.capability.delegatedEvidence else {
                        throw ToolArgumentError(path:"$.hostCalls.goal",issue:"Only a write that verifies the declared delivery can carry its goal.")
                    }
                }
                do {
                    let reply = try await self.execute(action,moreStepsInBatch:true)
                    #if DEBUG
                    ProgramInvocation.observeForCheck?(tool,binding.from != nil)
                    #endif
                    return ["result":reply]
                } catch is CancellationError { throw CancellationError() }
                catch let error as URLError where error.code == .timedOut { throw error }
                catch {
                    try ProgramAuthority.check()
                    guard !operation.writes, !(error is EffectUnconfirmed), !(error is TaskBlocker),
                          tool.capability.programAccess != .reviewed else { throw error }
                    return ["error":String(error.localizedDescription.prefix(512))]
                }
            }
        }
    }
}
