import Foundation

/// An effect needs a fresh request ID and an independent observation. The
/// ID comes from this submission or its actual receipt, never a prior turn.
@MainActor struct ServiceReadback {
    static let schema:[String:Any] = [
        "type":"object","additionalProperties":false,"required":["reference","target","match","arguments"],
        "description":"Verify a write by a separate read. arguments is a same-origin GET or registered query, or same-server read-only MCP call. Include waitFor with explicit terminal equals. Omit authorization and leave target missing. match points to the echoed ID. Both ID and status must match. Only a client-generated ID can recover a lost acknowledgement.",
        "properties":[
            "reference":["type":"string","maxLength":512,"description":"To generate a new UUID, point to a missing field under /json/ or MCP /arguments/. To use the ID issued by the service, point to /selected/key from this HTTP select or /result/... from this MCP receipt."],
            "target":["type":"string","maxLength":512,"description":"JSON pointer /query/field, /segments/0, registered query /json/field or MCP /arguments/field."],
            "match":["type":"string","maxLength":512],
            "arguments":["type":"object"]
        ] as [String:Any]
    ]
    private enum Reference {
        case generated(String)
        case issued(String)
    }
    private let reference:Reference
    private let binding:ProgramLink
    let original:[String:Any]
    let signature:String
    let query:[String:Any]
    let expected:HostOperation
    let match:String
    let state:String

    init?(_ tool:AgentToolName, arguments:inout [String:Any], agent:AgentController) throws {
        guard let raw = arguments["readback"] else { return nil }
        let invalid = ToolArgumentError(path:"$.readback",issue:"Use a fresh request ID, a read on the same service, its echoed ID and an explicit final status. No submission made.")
        let http = tool == .httpRequest
        let slots = http ? ["/segments/","/query/","/json/"] : ["/arguments/"]
        let keys:Set<String> = http ? ["url","method","service","query","segments","json","waitFor"] : ["server","name","arguments","waitFor"]
        guard http || tool == .callTool, let contract = raw as? [String:Any],
              let pointer = contract["reference"] as? String,
              let target = contract["target"] as? String, slots.contains(where:target.hasPrefix),
              let echo = contract["match"] as? String, echo.hasPrefix("/"), echo.count > 1,
              var lookup = contract["arguments"] as? [String:Any], keys.isSuperset(of:lookup.keys),
              let wait = try HostWait(lookup["waitFor"]), !wait.pointer.isEmpty, wait.pointer != echo,
              !wait.success.isEmpty, !wait.success.contains("") else { throw invalid }
        // Generate a new ID that also meets the outbound text policy. A UUID
        // occasionally contains a long, phone-number-like run of digits.
        guard let nonce = (0..<8).lazy.map({ _ in UUID().uuidString.lowercased() })
            .first(where:{ !JevRequestTriage.containsSensitiveText($0) }) else { throw invalid }
        match = echo
        state = wait.pointer
        original = arguments
        var evidence = contract
        let issued = pointer.hasPrefix(http ? "/selected/" : "/result/")
        if issued {
            if http {
                guard let fields = arguments["select"] as? [String:String],
                      let source = APIDataSpec.value(pointer,in:["selected":fields]) as? String,
                      source.isEmpty || source.hasPrefix("/"), arguments["asResource"] as? Bool != true else { throw invalid }
                evidence["$source"] = source
            }
            reference = .issued(pointer)
        } else {
            guard pointer.hasPrefix(http ? "/json/" : "/arguments/") else { throw invalid }
            let write = ProgramLink(source:"input",pointer:"/id",target:pointer)
            try write.check(tool,arguments:arguments,previous:nil)
            try write.apply(to:&arguments,input:["id":nonce],data:nil,receipts:[:])
            reference = .generated(nonce)
        }
        signature = RequestExecutionLedger.signature("readback",evidence,goal:nil)
        try ToolContract.validate(tool.rawValue,arguments)
        guard try HostOperation.resolve(tool,arguments:arguments,agent:agent).effect == .write else { throw invalid }

        let link = ProgramLink(source:"input",pointer:"/id",target:target)
        try link.check(tool,arguments:lookup,previous:nil)
        binding = link
        lookup["authorization"] = arguments["authorization"]
        if http {
            lookup["select"] = ["id":echo,"state":wait.pointer]
        } else {
            guard let server = arguments["server"] as? String, lookup["server"] as? String == server else { throw invalid }
        }

        // Validate the complete query shape before submitting. For service IDs
        // the probe is discarded and the real response is bound and rechecked.
        func probe(_ sample:Any) throws -> ([String:Any],HostOperation) {
            var candidate = lookup
            try link.apply(to:&candidate,input:["id":sample],data:nil,receipts:[:])
            let fields = try ToolContract.arguments(tool.rawValue,candidate)
            if http {
                guard let write = try ServiceAccess.resolve(arguments,defaults:agent.model.preferences),
                      let status = try ServiceAccess.resolve(fields,defaults:agent.model.preferences),
                      write.url.scheme == status.url.scheme, write.url.host == status.url.host, write.url.port == status.url.port
                else { throw invalid }
            }
            let resolved = try HostOperation.resolve(tool,arguments:fields,agent:agent)
            guard resolved.effect == .query else { throw invalid }
            return (fields,resolved)
        }
        let validated:([String:Any],HostOperation)
        do { validated = try probe(nonce) }
        catch let error as ToolArgumentError where issued && !http {
            // MCP can require a numeric input. No probe is sent to the server.
            guard let numeric = try? probe(1) else { throw error }
            validated = numeric
        }
        query = issued ? lookup : validated.0
        expected = validated.1
    }

    private static func identifier(_ value:Any?) -> String? {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        guard let text = APIDataSpec.scalar(value), !text.isEmpty, text.utf8.count <= 256,
              text != ".", text != "..", text.rangeOfCharacter(from:.whitespacesAndNewlines.union(.controlCharacters)) == nil,
              text.rangeOfCharacter(from:CharacterSet(charactersIn:"/\\?#%")) == nil,
              !JevRequestTriage.containsSensitiveText(text) else { return nil }
        return text
    }

    func run(_ action:PreparedAction, agent:AgentController,
             send:() async throws -> [String:Any]) async throws -> [String:Any] {
        let defaults = agent.model.preferences
        let epoch = defaults.string(forKey:OperationReview.epochKey)
        var receipt:[String:Any]
        do { receipt = try await send() }
        catch where PublicDataClient.temporary(error) || (error as? URLError)?.code == .cannotParseResponse {
            guard ToolExecutionScope.current?.effectStarted == true, case .generated = reference else { throw error }
            receipt = ["responseLost":true]
        }

        try ProgramAuthority.check()
        guard ToolExecutionScope.current?.effectStarted == true, ToolExecutionScope.current?.reviewedSubmission == true,
              action.request === agent.executionLedger,
              agent.steeringRevision == action.revision, defaults.string(forKey:OperationReview.epochKey) == epoch
        else { throw EffectUnconfirmed() }
        try agent.model.work.requirePrograms(action.programVersions)
        let id:String
        var resolved = query
        switch reference {
        case .generated(let value): id = value
        case .issued(let pointer):
            guard let value = APIDataSpec.value(pointer,in:receipt),
                  let token = Self.identifier(value) else { throw EffectUnconfirmed() }
            id = token
            let argument:Any = action.tool == .httpRequest ? token : value
            try binding.apply(to:&resolved,input:["id":argument],data:nil,receipts:[:])
        }
        var read = try agent.prepareAction(action.tool.rawValue,resolved)
        guard try HostOperation.resolve(read.tool,arguments:read.arguments,agent:agent) == expected else { throw EffectUnconfirmed() }
        // A different account on the same host is a separate authority.
        let extraAccount:Bool
        if read.tool == .httpRequest {
            let lookup = try ServiceAccess.resolve(read.arguments,defaults:defaults)
            let submission = try ServiceAccess.resolve(action.arguments,defaults:defaults)
            extraAccount = lookup?.service?.authenticated == true && lookup?.service?.id != submission?.service?.id
        } else { extraAccount = false }
        let parent = ProgramAuthority.context
        let context = ProgramAuthority.Context(purpose:parent?.purpose ?? agent.model.userText("核对提交结果","Verify submission"),
            freshConsent:true,current:{ parent?.current() != false && defaults.string(forKey:OperationReview.epochKey) == epoch &&
                agent.steeringRevision == action.revision && agent.executionLedger === action.request })
        let observed = try await ProgramAuthority.$context.withValue(context) {
            if !extraAccount {
                read.reviewedRead = try OperationReview.NextRead(agent:agent,tool:read.tool,arguments:read.arguments)
            }
            return try await agent.execute(read,moreStepsInBatch:true)
        }
        try ProgramAuthority.check()
        let selection = observed["selected"] as? [String:Any]
        let echoed = selection?["id"] ?? observed["result"].flatMap { APIDataSpec.value(match,in:$0) }
        guard observed["waitStatus"] as? String == "matched", Self.identifier(echoed) == id, context.current()
        else { throw EffectUnconfirmed() }
        let value = selection?["state"] ?? observed["result"].flatMap { APIDataSpec.value(state,in:$0) }
        receipt["readback"] = ["waitStatus":"matched","selected":["id":id,"state":value ?? NSNull()] as [String:Any]]
        receipt["verified"] = true
        if let status = value as? String, !status.isEmpty, status.count <= 64,
           status.rangeOfCharacter(from:.controlCharacters) == nil, !JevRequestTriage.containsSensitiveText(status) {
            agent.verifyOperation(agent.model.userText("已核对请求编号，服务返回「\(status)」。","Request ID verified. The service reported “\(status)”."))
        } else {
            agent.verifyOperation(agent.model.userText("已回查服务，请求编号和结果状态都匹配。","The service confirmed the request ID and expected status."))
        }
        return receipt
    }
}
