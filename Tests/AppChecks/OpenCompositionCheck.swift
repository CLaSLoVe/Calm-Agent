#if DEBUG
import AppKit
import SwiftUI
import WebKit

@MainActor
enum OpenCompositionCheck {
    static func run(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment()
        defer { trial.finish() }
        let model = trial.model
        model.settings.interfaceLanguage = "English"
        model.settings.commandBarLanguage = .english
        let first = try model.startTimer(seconds:420,title:"Kiln")
        let second = try model.startTimer(seconds:420,title:"Glaze")
        model.timerAction(first,action:"toggle")
        model.timerAction(second,action:"toggle")
        guard let timer = model.work.view(first)?.selected, let other = model.work.view(second)?.selected,
              let start = Int(model.work.artifact(timer)?.exposedValues["remainingSeconds"] ?? "") else { throw PipelineFailure.execution }
        var reads = 0
        let amount = Int.random(in:7...39)
        model.apiData = APIDataService(code:model.taskCode,fetch:{ _ in
            reads += 1
            return ["count":amount + reads]
        })
        let spec = APIDataSpec(url:"https://example.org/batches",
            fields:[.init(key:"count",label:"Items",pointer:"/count")],
            card:.init(kind:.reading,primaryKey:"count",subject:"Batch"))
        let initial = try await model.apiData.read(spec)
        let api = try model.retainWorkResult(title:"Batch",values:initial,spec:spec)
        let local = try model.work.retain(title:"Capacity",values:["seconds":"0","items":"0","total":"0"],
            definition:WorkDefinition(fields:["seconds","items"],actions:[
                .init(id:"combine",kind:.code,code:"return {state:{total:Number(input.seconds)*Number(input.items)}}")
            ]),design:WorkDesign(),goalID:nil)
        let ids = [timer,api,local]
        let values = [["result":timer.uuidString,"key":"remainingSeconds","name":"duration"],
                      ["result":api.uuidString,"key":"count","name":"quantity"],
                      ["result":local.uuidString,"key":"total","name":"capacity"]]
        let controls: [[String:Any]] = [
            ["name":"extend","result":timer.uuidString,"action":"addMinute"],
            ["name":"read","result":api.uuidString,"action":"refreshData"],
            ["name":"multiply","result":local.uuidString,"action":"combine","inputs":["seconds":"duration","items":"quantity"]]
        ]
        let markup: [String:Any] = [
            "glance":["subject":"Kiln","valueKey":"capacity"],
            "html":"""
            <section class="calm-surface calm-stack"><strong data-bind="capacity"></strong>
            <div>Seconds <span data-bind="duration"></span></div><div>Items <span data-bind="quantity"></span></div>
            <div class="calm-actions"><button class="calm-primary" data-action="multiply">Calculate</button>
            <button data-action="extend">+1 min</button><button data-action="read">Refresh</button></div></section>
            """
        ]
        let run = RequestRun(model:model)
        let agent = run.agent
        agent.nativeRequestActive = true
        agent.currentRequest = "Use the kiln timer and batch count to calculate available seconds."
        func arguments(_ buttons: [[String:Any]]) throws -> [String:Any] {
            try ToolContract.arguments("present_results",["title":"Kiln","layout":"together","results":ids.map(\.uuidString),
                "composition":["values":values,"controls":buttons] as [String:Any],"markup":markup])
        }
        var wrong = controls
        wrong[0]["result"] = other.uuidString
        do {
            _ = try await agent.presentResults(arguments(wrong))
            throw PipelineFailure.execution
        } catch is ToolArgumentError {}
        try verify(model.work.snapshot.views.count == 2 && reads == 1,"A button outside the declared source set cannot publish or act")
        let reply = try await agent.presentResults(arguments(controls))
        guard let raw = (reply["views"] as? [String])?.first, let id = UUID(uuidString:raw),
              let task = model.sideTasks.first(where: { $0.id == id }) else { throw PipelineFailure.presentation }
        try verify(reads == 1 && task.artifactIDs == ids,"Native, remote and local sources compose without another fetch")
        var sibling = try arguments(controls)
        var alternative = markup
        alternative["glance"] = ["subject":"Kiln B","valueKey":"capacity"]
        sibling["title"] = "Kiln B"
        sibling["markup"] = alternative
        let next = try await agent.presentResults(sibling)
        guard let siblingID = (next["views"] as? [String])?.first.flatMap(UUID.init(uuidString:)), siblingID != id,
              let secondTask = model.sideTasks.first(where:{ $0.id == siblingID }) else { throw PipelineFailure.presentation }
        let panel = NSPanel(contentRect:NSRect(x:-18000,y:-18000,width:260,height:44),
                            styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        defer { panel.orderOut(nil) }
        let host = NSHostingView(rootView:HStack(spacing:6) {
            ForEach([task,secondTask]) { item in CalmTaskControl(model:model,task:item) }
        })
        panel.contentView = host
        panel.orderBack(nil)
        let names = try await BuiltinCardsCheck.capsuleNames(host,titles:["Kiln","Kiln B"],value:0)
        try verify(names == Set(["Kiln","Kiln B"]) && reads == 1,
                   "Separate compositions of the same sources retain distinct unclipped names beside identical readings")
        panel.orderOut(nil)
        let window = NSWindow(contentRect:NSRect(x:-16000,y:-16000,width:300,height:320),styleMask:.borderless,backing:.buffered,defer:false)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let web = try await SimpleTaskPilot.expanded(model,task:task,window:window)
        func click(_ alias:String, key:String, expected:String) async throws {
            try await SimpleTaskPilot.click(web,action:alias)
            for _ in 0..<100 {
                if await SimpleTaskPilot.reading(web,key:key).contains(expected) { return }
                try await Task.sleep(for:.milliseconds(40))
            }
            throw AppError.message("Missing projected result after " + alias + ": " + key + " expected " + expected)
        }
        try await click("extend",key:"duration",expected:String(start+60))
        try verify(model.work.artifact(other)?.exposedValues["remainingSeconds"] == String(start),
                   "An aliased native action leaves the identical-duration sibling unchanged")
        try await click("read",key:"quantity",expected:String(amount+2))
        let expected = (start+60)*(amount+2)
        try await click("multiply",key:"capacity",expected:String(expected))
        let restored = WorkRepository(defaults:model.preferences)
        try verify(reads == 2 && restored.view(id)?.composition?.controls?.count == 3 &&
            restored.artifact(local)?.values["total"] == String(expected),
            "A rendered joint card refreshes its API and computes from current readings, then reloads its bindings")
        var invalid = controls
        invalid[1]["inputs"] = ["seconds":"duration"]
        do {
            _ = try await agent.presentResults(arguments(invalid))
            throw PipelineFailure.execution
        } catch is ToolArgumentError {}
        try verify(model.work.view(id)?.composition == restored.view(id)?.composition && reads == 2,
                   "A rejected remote input cannot replace a successful joint card")
        let args = try ToolContract.arguments("run_code",["resultBindings":Array(values.prefix(2)),
            "code":"return {state:{difference:Number(input.duration)-Number(input.quantity)}}"])
        _ = try await agent.executeWorkspaceTool("run_code",args,revision:agent.steeringRevision)
        let got = (agent.codeReceipt?.result["state"] as? [String:Any])?["difference"] as? Int
        try verify(got == start+60-amount-2 && reads == 2,"One-shot computation reads the retained API and native fields by identity")
        run.attachments = ["local":"9"]
        run.sourceMaterial = SubmittedMaterial(values:["selection":"5","document":"3"],recipient:nil)
        agent.activeTaskID = id
        try await RequestRun.$current.withValue(run) {
            let request: [String:Any] = ["filename":"mix.json","resultBindings":Array(values.prefix(2)),
                "code":"return {content:JSON.stringify([Number(input.duration),Number(input.quantity),Number(input.sources.document)+Number(input.sources.selection)+Number(input.files.local)])}"]
            _ = try await agent.executeWorkspaceTool("write_document",ToolContract.arguments("write_document",request),revision:agent.steeringRevision)
        }
        guard let file = model.sideTasks.first(where:{ $0.id == agent.activeTaskID })?.workFile else { throw PipelineFailure.execution }
        defer { file.discardUnpublished() }
        let actual = try JSONDecoder().decode([Int].self,from:Data(contentsOf:file.existingURL()))
        try verify(actual == [start+60,amount+2,17] && agent.activeTaskID != id &&
                   model.work.view(id)?.composition == restored.view(id)?.composition && model.work.artifact(local)?.values["total"] == String(expected),
                   "Export joins a document, selection, attachment, timer and API without replacing the source card")
        // The unknown effect is on the API artifact. Replaying it, even
        // under a different action name, is forbidden. Local work is independent.
        let priorLedger = agent.executionLedger
        agent.executionLedger = RequestExecutionLedger()
        defer { agent.executionLedger = priorLedger }
        agent.executionLedger.settle(agent.executionLedger.reserve(.result(api)), uncertain: true)
        do {
            _ = try await agent.execute("operate_result",["result":api.uuidString,"action":"refreshData"])
            throw PipelineFailure.execution
        } catch is EffectUnconfirmed {}
        _ = try await agent.execute("inspect_results", ["valuesFor":[local.uuidString]])
        guard let previous = model.work.artifact(local),
              model.work.update(local, expecting:previous.revision, { $0.values["total"] = "23" }) else { throw PipelineFailure.execution }
        var command: [String:Any] = ["result":local.uuidString,"action":"combine","fields":["seconds":"3","items":"5"]]
        let conflict = try await agent.execute("operate_result", command)
        try verify(conflict["operationPerformed"] as? Bool == false && model.work.artifact(local)?.values["total"] == "23",
            "An intervening project update reaches the model without overwriting it")
        command["resolution"] = conflict["applyToCurrent"]
        _ = try await agent.execute("operate_result", command)
        try verify(reads == 2 && model.work.artifact(local)?.values["total"] == "15",
                   "Unconfirmed effects block the same object while an unrelated local calculation can complete")
        let secret = try model.work.retain(title:"Private",values:["input":"private draft"],definition:WorkDefinition(actions:[
            .init(workflow:.init(source:.field,steps:[.init(op:.transform,code:"return {state:{text:input.text}}")],button:"Save"),id:"process",kind:.workflow)
        ]),design:WorkDesign(),goalID:nil)
        let privateField = ResultBinding(name:"copy",result:secret,key:"input")
        try verify((try? privateField.resolve(in:model.work)) == nil,"Composition cannot bind a private workflow input")
    }
}
#endif
