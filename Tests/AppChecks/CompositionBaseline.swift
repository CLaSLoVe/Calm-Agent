#if DEBUG
import AppKit

@MainActor
enum CompositionBaseline {
    private static func answer(diagnostics:Bool) async throws -> [String:Any] {
        let trial = FreshExperiment(), model = trial.model
        let previous = Diagnostics.benchmarkEvents
        defer { trial.finish(); Diagnostics.benchmarkEvents = previous }
        Diagnostics.benchmarkEvents = diagnostics ? [] : nil
        var decisions = 0
        model.commandUnderstandingCheck = { _ in
            decisions += 1
            return #"{"action":"answer","message":"4"}"#
        }
        model.agent.completionOverride = { _ in throw PipelineFailure.execution }
        model.selectChat(true,restoreFocus:false)
        model.command = "What is the radius of a circle with diameter 8?"
        let start = ProcessInfo.processInfo.systemUptime
        model.sendCommand(forceNewTask:true)
        await model.dialogueJob?.value
        for run in model.commandRuns { await run.job?.value }
        guard model.messages.last?.text == "4", decisions == 1 else { throw PipelineFailure.execution }
        return ["decisions":decisions,"ms":(ProcessInfo.processInfo.systemUptime-start)*1000]
    }

    static func measure() async throws -> [String:Any] {
        let plain = try await answer(diagnostics:false)
        let traced = try await answer(diagnostics:true)
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let run = RequestRun(model:model,submission:.init(request:"Inspect the catalog, then calculate its size.",history:[]))
        return try await RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.nativeRequestActive = true
            let clock = ProcessInfo.processInfo
            var report:[String:Any] = ["answer":plain,"answerWithDiagnostics":traced]
            let request:[String:Any] = [
                "hostCalls":[["id":"records","tool":"inspect_results","arguments":["offset":10000]] as [String:Any]],
                "code":"if (!input.host) return {request:'records'}; return {state:{total:String(input.host.result.results.length)}}"
            ]
            func samples(_ name:String, _ body:() async throws -> Void) async throws {
                try await body()
                var times = [Double]()
                for _ in 0..<12 {
                    let start = clock.systemUptime
                    try await body()
                    times.append((clock.systemUptime-start)*1000)
                }
                report[name] = times
            }
            try await samples("directMS") { _ = try await agent.execute("inspect_results",["offset":10000]) }
            try await samples("localMS") { _ = try await agent.execute("run_code",["code":"return {state:{total:'0'}}"]) }
            do {
                try await samples("composedMS") {
                    let receipt = try await agent.execute("run_code",request)
                    guard let result = receipt["result"] as? [String:Any], let state = result["state"] as? [String:String],
                          state["total"] == "0" else { throw AppError.message("Missing resumed result") }
                }
            } catch { report["failure"] = error.localizedDescription }
            report["programLibrary"] = AgentToolRegistry.parameters["program_library"] != nil
            report["capabilities"] = ["hostCalls","resourceRanges","retainLocalFiles"].filter { key in
                AgentToolRegistry.parameters.values.contains { ($0["properties"] as? [String:Any])?[key] != nil }
            }
            return report
        }
    }

    static func run() async {
        do {
            let report = try await measure()
            print(JSONText.encode(report))
            exit(report["failure"] == nil ? 0 : 1)
        } catch { print(error.localizedDescription); exit(2) }
    }
}
#endif
