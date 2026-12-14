#if DEBUG
import Foundation

@MainActor
enum ProgramCompositionCheck {
    typealias Object = [String:Any]
    static func run(verify:(Bool,String) throws -> Void) async throws {
        let files = RequestExecutionLedger()
        try files.declare([.init(result:"coordinates",evidence:.file,filename:"points.csv"),
                           .init(result:"metadata",evidence:.file,filename:"info.txt")])
        let proof = RequestExecutionLedger.Receipt(result:[:],verification:ToolVerification(reply:"written"))
        let first = RequestExecutionLedger.Outcome.file(UUID(),name:"points.csv")
        files.record(proof,for:[0,1],outcomes:[first,first],existing:[])
        try verify(!files.complete && files.fulfilled[0] != nil,"one file identity cannot earn two delivery receipts")
        let both = RequestExecutionLedger()
        try both.declare(files.deliveries)
        both.record(proof,for:[1,0],outcomes:[first,.file(UUID(),name:"info.txt")],existing:[])
        try verify(both.complete && both.fulfilled[0]?.outcome == first,"one execution proves two distinct outputs independent of order")
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let run = RequestRun(model:model,submission:.init(request:"Compute from a retained result",history:[]))
        try await RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.nativeRequestActive = true
            agent.currentRequest = "Save and update a verified function"
            let id = try model.work.retain(title:"Vessel",values:["depth":"43"],definition:WorkDefinition(),design:WorkDesign(),goalID:nil)
            let calls:[Object] = [["id":"list","tool":"inspect_results","arguments":Object()],
                                  ["id":"read","tool":"inspect_results","from":"list","arguments":Object()]]
            let code = """
                if (!input.host) return {request:'list'};
                if (input.host.id==='list') return {request:'read',select:[input.host.result.results.findIndex(x=>x.title==='Vessel')]};
                let x=input.host.result.results[0]; return {state:{id:x.id,depth:String(+x.values.depth+7)}};
                """
            let receipt = try await agent.execute("run_code",["hostCalls":calls,"code":code])
            let state = (receipt["result"] as? Object)?["state"] as? [String:String]
            try verify(state == ["id":id.uuidString,"depth":"50"],"program binds unknown returned ID and reads public fields")
            func rejected(_ body:() async throws -> Void) async -> Bool {
                do { try await body(); return false } catch { return true }
            }
            try verify(await rejected { _ = try ProgramInvocation.bindings(calls,background:true) },"background cannot inherit project discovery")
            let instruments:[Object] = ["display","thermal"].map { kind in
                ["id":kind,"tool":"device_capabilities","arguments":["operation":"read","id":kind]]
            }
            let report = """
                const h = input.host;
                if (!h) return {request:'display'};
                if (h.id==='display') {
                  const {width,height} = h.result.values;
                  return {request:'thermal',carry:width*height};
                }
                return {state:{area:String(h.carry),pressure:h.result.values.pressure}};
                """
            let measured = try await agent.execute("run_code",["hostCalls":instruments,"code":report])
            let sample = (measured["result"] as? Object)?["state"] as? [String:String]
            let screen = try DeviceCapability.execute(["operation":"read","id":"display"],model:model)["values"] as? Object
            guard let w = screen?["width"] as? CGFloat, let h = screen?["height"] as? CGFloat else { throw PipelineFailure.execution }
            try verify(Double(sample?["area"] ?? "") == Double(w*h) && ["nominal","fair","serious","critical"].contains(sample?["pressure"] ?? ""),
                       "A program combines native display and thermal readings without hardcoded values")
            try verify(await rejected { _ = try ProgramInvocation.bindings(instruments,background:true) },
                       "An unattended public-data job cannot inherit interactive device access")
            try verify(await rejected { _ = try ProgramInvocation.bindings([["id":"loop","tool":"run_code","arguments":Object()]],background:false) },"program recursion refused")
            try verify(await rejected { _ = try await agent.execute("run_code",["hostCalls":calls,"code":"void input.host; return {request:'list'}"]) },"spent bindings cannot be repeated")
            let runtime = TaskCodeRuntime()
            runtime.timeout = 0.0001
            try verify(await rejected { _ = try await runtime.run(code:"return {state:{v:'late'}}") } && runtime.runningCount == 0,
                       "a worker exiting between deadline and memory check cannot commit a late result")
            var attempts = 0
            let previous = ToolExecutionContext.beforeExecutionCheck
            ToolExecutionContext.beforeExecutionCheck = { tool in
                if tool == "inspect_results" {
                    attempts += 1
                    if attempts == 2 { throw PipelineFailure.targetUnavailable }
                }
            }
            defer { ToolExecutionContext.beforeExecutionCheck = previous }
            let recovery = """
                const h=input.host;
                if (!h) return {request:'list'};
                if (h.id==='list') return {request:'read',select:[0],carry:h.result.total};
                if (h.error) return {request:'other',carry:h.carry};
                return {state:{kept:String(h.carry),later:String(h.result.total)}};
                """
            let recovered = try await agent.execute("run_code",["hostCalls":calls + [["id":"other","tool":"inspect_results","arguments":["offset":1]]],
                                             "code":recovery])
            ToolExecutionContext.beforeExecutionCheck = previous
            let values = (recovered["result"] as? Object)?["state"] as? [String:String]
            try verify(attempts == 3 && values?["kept"] != nil && values?["later"] == values?["kept"],
                       "a failed intermediate read leaves the first observation usable on a different path")
            func draft(_ delta:Int) async throws -> String {
                let result = try await agent.execute("develop",["code":"return {y:+input.x+\(delta)}",
                    "cases":[["input":["x":4],"expected":["y":4+delta]]]])
                guard let key = result["program"] as? String else { throw PipelineFailure.execution }
                return key
            }
            let save:Object = ["operation":"save","authorization":"requested","title":"Offset","draft":try await draft(3)]
            let saved = try await agent.execute("program_library",save)
            guard let token = saved["program"] as? String else { throw PipelineFailure.execution }
            let reloaded = WorkRepository(defaults:model.preferences)
            try verify(reloaded.program(token)?.history.first?.checks == 1,"saved pure method survives reload")
            let old = agent.programs
            agent.programs = ProgramWorkspace()
            let args:Object = ["code":token,"input":["x":9]]
            try verify(await rejected { _ = try agent.prepareAction("run_code",args) },"fresh caller must discover exact method version")
            _ = try await agent.execute("program_library",["operation":"inspect"])
            let prepared = try agent.prepareAction("run_code",args)
            let reused = try await agent.execute(prepared)
            try verify((reused["result"] as? Object)?["y"] as? Int == 12,"fresh caller supplies new inputs")
            var edit = save
            edit["program"] = token
            edit["draft"] = try await draft(8)
            let updated = try await agent.execute("program_library",edit)
            try verify(await rejected { _ = try await agent.execute(prepared) },"prepared call rejected after dependency update")
            let restored = try await agent.execute("program_library",["operation":"restore","program":updated["program"]!,"restoreVersion":1,"authorization":"requested"])
            try verify(restored["version"] as? Int == 3 && restored["digest"] as? String == saved["digest"] as? String && model.work.artifact(id)?.values["depth"] == "43","restore appends a revision and leaves source untouched")
            agent.programs = old
            let action = TaskSurfaceAction(id:"advance",kind:.code,code:"return {state:{n:String(+state.n+1)}}")
            let target = try model.work.retain(title:"Counter",values:["n":"0"],definition:.init(actions:[action]),design:WorkDesign(),goalID:nil)
            let ledger = agent.executionLedger
            _ = try await agent.execute("inspect_results",["valuesFor":[target.uuidString]])
            guard let initial = model.work.artifact(target)?.revision else { throw PipelineFailure.execution }
            try ledger.declare([.init(result:"advance",evidence:.project,target:target.uuidString,operation:"advance",
                                      binding:.init(artifact:target,revision:initial)),.init(result:"export",evidence:.file)])
            let write:Object = ["result":target.uuidString,"action":"advance"]
            let delegated:Object = ["id":"apply","tool":"operate_result","goal":0,
                "arguments":write.merging(["authorization":"requested"]) { _,new in new }]
            let sequence:Object = ["hostCalls":[delegated],"code":"if(!input.host)return {request:'apply'};throw Error('simulated interruption after commit')"]
            try verify(await rejected { _ = try await agent.execute("run_code",sequence) },"program interrupted after nested operation")
            let committed = model.work.artifact(target)
            try verify(committed?.values["n"] == "1" && ledger.fulfilled[0]?.artifact?.revision == committed?.revision &&
                !ledger.complete,"only actual nested write fulfills its bound project, leaving export pending")
            _ = try await agent.execute("operate_result",write,goal:0)
            try verify(model.work.artifact(target)?.revision == committed?.revision &&
                       model.work.artifact(target)?.values["n"] == "1","direct resume consumes the nested receipt without repeating the effect")
            try verify(await rejected { _ = try await agent.execute("operate_result",write) },"dropping the goal cannot repeat the operation")
            let publicSources:[Object] = [["id":"one","tool":"search_public","arguments":["query":"reference"]],
                                          ["id":"two","tool":"read_public","from":"one","arguments":Object()],
                                          ["id":"three","tool":"read_public","from":"two","arguments":["raw":true]]]
            let bindings = try ProgramInvocation.bindings(publicSources,background:true)
            try verify(bindings.count == 3,"two providers export compatible public references without a route table")
            try verify(await rejected {
                _ = try ProgramInvocation.bindings([calls[0],["id":"send","tool":"read_public","from":"list","arguments":Object()]],background:false)
            },"project references cannot become network arguments")
            try verify(await rejected {
                _ = try await agent.runBoundProgram(code:"return {}",worker:.init(values:[:],sourceValues:nil,sourceNotes:"",requiredReads:[]),
                                                    state:[:],calls:calls,isCurrent:{false})
            },"revoked caller cannot start a continuation")
        }
    }
}
#endif
