#if DEBUG
import AppKit

@MainActor
enum CompositionLive {
    static func run() async {
        let args = CommandLine.arguments
        guard AcceptanceModel.active, let index = args.firstIndex(of:"--verify-composition-only"),
              args.indices.contains(index+2) else { exit(2) }
        let suite = args[index+1], folder = URL(fileURLWithPath:args[index+2])
        let passed:Bool
        switch suite {
        case "runtime-event-live": passed = await RuntimeEventLive.run(folder)
        case "partial-delivery-live": passed = await PartialDeliveryLive.run(folder)
        case "resource-binding-live": passed = await ResourceBindingLive.run(folder)
        case "program-call-live", "program-library-live": passed = await program(suite,folder:folder)
        default: exit(2)
        }
        let report:[String:Any] = ["ok":passed,"checks":[suite],"model":AcceptanceModel.name,"service_tier":AcceptanceModel.tier]
        try? JSONSerialization.data(withJSONObject:report).write(to:URL(fileURLWithPath:"/tmp/orvlet-\(suite).json"),options:.atomic)
        exit(passed ? 0 : 1)
    }

    private static func program(_ suite:String, folder:URL) async -> Bool {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        model.settings.useFast = false
        model.settings.main.model = AcceptanceModel.name
        Diagnostics.benchmarkEvents = []
        var calls = [String](), checks = [String](), failure = "", prompts = [String]()
        ProgramInvocation.observeForCheck = { tool,dynamic in calls.append(tool.rawValue + (dynamic ? ":bound" : "")) }
        defer {
            ProgramInvocation.observeForCheck = nil
            let report:[String:Any] = ["calls":calls,"checks":checks,"error":failure,"prompts":prompts,
                "trace":Diagnostics.benchmarkEvents ?? [],"model":AcceptanceModel.name,"service_tier":AcceptanceModel.tier]
            try? JSONSerialization.data(withJSONObject:report).write(to:folder.appendingPathComponent(suite+"-details.json"),options:.atomic)
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            for file in model.sideTasks.compactMap(\.workFile) { file.discardUnpublished() }
            trial.finish()
        }
        @MainActor func submit(_ prompt:String) async throws {
            prompts.append(prompt)
            model.selectChat(true,restoreFocus:false)
            try await GoalProtocolCheck.enter(prompt,model:model,launcher:launcher)
            for _ in 0..<1500 {
                if model.commandRuns.contains(where:{ $0.choice != nil }) { throw AppError.message("Unexpected strategy pause") }
                if !model.busy && model.globalRoutingTask == nil && model.pendingRoutingRequests.isEmpty && model.commandRuns.isEmpty { return }
                try await Task.sleep(for:.milliseconds(100))
            }
            throw URLError(.timedOut)
        }
        do {
            if suite == "program-call-live" {
                let seed = Int.random(in:150...750)
                for (title,value) in [("燕鸥",seed),("海鹦",seed+3),("北极燕鸥",seed+9)] {
                    _ = try model.work.retain(title:title,values:["rings":String(value)],definition:WorkDefinition(),design:WorkDesign(),goalID:nil)
                }
                try await submit("写一个 JavaScript 程序，运行时由它先向宿主查项目目录，再依据目录里名称以「燕鸥」结尾的记录，只向宿主索取这些记录的公开字段。程序自己使用第一轮拿到的记录引用，不能写死编号或数值。合计 rings，把结果给我一个 total.json，内容为一个整数属性 total。")
                var urls = Set<URL>()
                for card in model.listedTasks where !card.hidden {
                    if let file = card.workFile { urls.insert(try file.existingURL()) }
                    for attachment in model.attachments(for:card.id) { urls.insert(try model.attachmentURL(attachment)) }
                }
                guard urls.contains(where:{ url in
                    guard let data = try? Data(contentsOf:url) else { return false }
                    return (try? JSONDecoder().decode([String:Int].self,from:data)) == ["total":seed*2+9]
                }) else { throw AppError.message("No matching delivered JSON.") }
                checks.append("Randomized source totals verified from delivered bytes")
                guard calls.contains("inspect_results:bound") else { throw AppError.message("No data-dependent call observed.") }
                checks.append("An unknown record ID crossed the worker boundary via a real receipt")
            } else {
                try await submit("在程序库保存一个可复用的纯 JS 函数，名叫「刻度换算」。读 input.x，返回 {state:{y:字符串}}，y 等于 x 的三倍加二。用两个不同的虚构输入断言输出，验证后保存。")
                guard let saved = model.work.snapshot.programs?.values.first, let revision = saved.history.first,
                      revision.checks >= 2 else { throw AppError.message("Missing tested saved definition.") }
                checks.append("Saved with assertions")
                let x = Int.random(in:20...80)
                try await submit("新建独立的换算项目，使用我程序库里已验证的「刻度换算」函数作为按钮动作，不要重写算法。输入 x 初始为 \(x)，点按钮后显示 y。")
                guard let project = model.work.snapshot.artifacts.values.first(where:{ item in
                    item.definition.actions.contains(where:{ $0.code == revision.code })
                }), let op = project.definition.actions.first(where:{ $0.code == revision.code }) else {
                    throw AppError.message("The new project did not use the saved definition.")
                }
                let run = RequestRun(model:model,submission:.init(request:"Verify the installed action",history:[]))
                try await RequestRun.$current.withValue(run) {
                    run.agent.nativeRequestActive = true
                    _ = try await run.agent.execute("inspect_results",["valuesFor":[project.id.uuidString]])
                    _ = try await run.agent.execute("operate_result",["result":project.id.uuidString,"action":op.id,"fields":["x":String(x)]])
                }
                guard model.work.artifact(project.id)?.values["y"] == String(3*x+2) else { throw PipelineFailure.execution }
                checks.append("Installed action executed against fresh input")
                try await submit("将程序库中「刻度换算」升级为四倍加二，输入输出接口不变。验证并更新原程序，保留已安装的项目原样。")
                guard model.work.snapshot.programs?[saved.id]?.history.count == 2 else { throw PipelineFailure.execution }
                try await submit("把程序库的「刻度换算」恢复为第一个版本，已安装的项目不要改。")
                let reload = WorkRepository(defaults:model.preferences)
                guard let restored = reload.snapshot.programs?[saved.id], restored.history.count == 3, restored.history.last == revision,
                      reload.artifact(project.id)?.values["y"] == String(3*x+2) else { throw PipelineFailure.execution }
                checks.append("Recovered first definition without modifying installed data")
            }
            return true
        } catch { failure = error.localizedDescription; return false }
    }
}
#endif
