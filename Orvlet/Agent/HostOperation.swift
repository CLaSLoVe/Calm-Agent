import Foundation
import Combine

/// The dispatcher and the concrete transport resolve the same operation. Reads
/// must reach the source every time. Only effects get replay protection.
@MainActor struct HostOperation: Equatable {
    enum Effect { case query, gesture, write }
    let effect:Effect
    var registration:UUID? = nil
    var definition:String? = nil
    var endpoint:String? = nil
    var writes:Bool { effect != .query }

    static func resolve(_ tool:AgentToolName, arguments:[String:Any], agent:AgentController) throws -> Self {
        let result:Self
        switch tool.capability.effect {
        case .http:
            let call = try ServiceAccess.resolve(arguments,defaults:agent.model.preferences)
            result = Self(effect:call?.read == false ? .write : .query,registration:call?.service?.id,
                          endpoint:call?.read == false ? call?.url.absoluteString : nil)
            if call == nil, arguments["waitFor"] != nil { throw PipelineFailure.interpretation }
        case .server:
            let (server,name) = try agent.resolveServer(arguments)
            result = Self(effect:server.readOnly(name) ? .query : .write,
                          registration:server.registrationID,definition:try server.fingerprint(name))
        case .pageAction where arguments["action"] as? String == "scroll" ||
            (arguments["action"] as? String == "pointer" && (arguments["operation"] as? String ?? "click") != "click"):
            // Coordinates alone cannot identify an independent step in a drag.
            result = Self(effect:.gesture)
        case .read: result = Self(effect:.query)
        case .write, .pageAction: result = Self(effect:.write)
        case .fileAccess:
            result = Self(effect:arguments["code"] != nil || arguments["saveResources"] != nil ? .write : .query)
        case .taskControl:
            result = Self(effect:arguments["operation"] as? String == "inspect" ? .query : .write)
        case .calendar:
            result = Self(effect:["calendars","query"].contains(arguments["operation"] as? String ?? "") ? .query : .write)
        }
        if arguments["waitFor"] != nil, result.effect != .query {
            throw ToolArgumentError(path:"$.waitFor",issue:"Wait using a read-only status operation. Submit a change once.")
        }
        return result
    }

    func identity(_ arguments:[String:Any], gestureID:UUID) -> [String:Any] {
        var identity = arguments
        if effect == .write {
            // Compare the effective destination even when the caller switched
            // from a literal URL to individual segments. Response options do
            // not change the submitted mutation.
            if let endpoint {
                identity["url"] = endpoint
                for field in ["segments","query","select","asResource"] { identity.removeValue(forKey:field) }
            }
            if endpoint != nil || definition != nil { identity.removeValue(forKey:"readback") }
        }
        if let registration { identity["$registration"] = registration.uuidString }
        if let definition { identity["$definition"] = definition }
        if effect == .gesture && arguments["stepID"] == nil { identity["$gesture"] = gestureID.uuidString }
        return identity
    }

    static let stepSchema:[String:Any] = [
        "type":"string","minLength":1,"maxLength":80,
        "description":"Stable logical step ID. Reuse it for the same effect. Use distinct IDs only for separately intended identical effects. Never resubmit an uncertain write."
    ]
}

/// Repeat an authorized observation, never a submission. The predicate belongs
/// to the calling program. It describes data, not an inferred task or workflow.
@MainActor struct HostWait {
    static let schema:[String:Any] = [
        "type":"object","description":"Poll a read only. Select a JSON pointer in the response body or MCP result. Stop at a listed scalar, or when a value exists if equals is omitted. Timeout returns the last observation as pending. Never repeat the submission.",
        "properties":[
            "pointer":["type":"string","maxLength":512],
            "equals":["type":"array","items":["type":"string"],"minItems":1,"maxItems":32] as [String:Any],
            "failed":["type":"array","items":["type":"string"],"maxItems":32] as [String:Any],
            "seconds":["type":"integer","minimum":1,"maximum":600] as [String:Any],
            "interval":["type":"number","minimum":0.25,"maximum":60] as [String:Any]
        ] as [String:Any],"required":["pointer"]
    ]
    let pointer:String
    let success:Set<String>
    let failure:Set<String>
    let seconds:Int
    let interval:Double

    init?(_ raw:Any?) throws {
        guard let raw else { return nil }
        try ToolContract.validate(raw,schema:Self.schema,path:"$.waitFor")
        guard let fields = raw as? [String:Any], let key = fields["pointer"] as? String,
              key.isEmpty || key.hasPrefix("/") else {
            throw ToolArgumentError(path:"$.waitFor.pointer",issue:"Select a JSON pointer in the returned data.")
        }
        pointer = key
        success = Set(fields["equals"] as? [String] ?? [])
        failure = Set(fields["failed"] as? [String] ?? [])
        guard failure.isDisjoint(with:success) else { throw PipelineFailure.interpretation }
        seconds = fields["seconds"] as? Int ?? 30
        interval = (fields["interval"] as? NSNumber)?.doubleValue ?? 1
    }

    struct Sample {
        var payload:[String:Any]
        let value:Any?
        var suggestedDelay:Double? = nil
    }

    static func run(_ wait:Self?, current:() -> Bool, fetch:@escaping @MainActor () async throws -> Sample) async throws -> [String:Any] {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(wait?.seconds ?? 0)
        func check() throws {
            try ProgramAuthority.check()
            guard current() else { throw CancellationError() }
        }
        var count = 0, retried = false
        let run = RequestRun.current
        let priorDetail = run?.reviewDetail
        var progress:String?
        var update = clock.now
        defer {
            if let run, let progress, run.reviewDetail == progress {
                run.reviewDetail = priorDetail
                run.model.objectWillChange.send()
            }
        }
        var last = [String:Any]()
        while true {
            try check()
            if wait != nil, count > 0, clock.now >= deadline { return last }
            let sample:Sample
            if wait != nil {
                let duration = clock.now.duration(to:deadline).components
                let remaining = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
                do { sample = try await DecisionLimit.run(seconds:remaining,operation:fetch) }
                catch where PublicDataClient.temporary(error) {
                    try check()
                    let next = clock.now + .seconds(wait?.interval ?? 1)
                    if !retried, next < deadline {
                        try DecisionLimit.claimRetry(or:error)
                        retried = true
                        try await Task.sleep(until:next,clock:.continuous)
                        continue
                    }
                    guard count > 0 else { throw error }
                    return last
                }
            } else { sample = try await fetch() }
            try check()
            count += 1
            last = sample.payload
            guard let wait else { return last }
            last["observations"] = count
            last["waitStatus"] = "pending"
            if clock.now >= deadline { return last }
            let selected = sample.value.flatMap { APIDataSpec.value(wait.pointer,in:$0) }
            let text = selected.flatMap { item -> String? in
                if let flag = item as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() {
                    return flag.boolValue ? "true" : "false"
                }
                return APIDataSpec.scalar(item)
            }
            if let text, wait.failure.contains(text) { last["waitStatus"] = "failed"; return last }
            if wait.success.isEmpty ? (selected != nil && !(selected is NSNull)) :
                (text.map { wait.success.contains($0) } ?? false) {
                last["waitStatus"] = "matched"
                return last
            }
            if let run, clock.now >= update, run.model.commandRuns.contains(where:{ $0 === run }) {
                update = clock.now + .seconds(1)
                progress = run.model.userText("等待结果 · 已查询 \(count) 次","Waiting for result · \(count) checks")
                run.reviewDetail = progress
                run.model.objectWillChange.send()
            }
            let delay = min(600,max(wait.interval, sample.suggestedDelay ?? 0))
            try await Task.sleep(until:min(deadline,clock.now + .seconds(delay)),clock:.continuous)
        }
    }
}
