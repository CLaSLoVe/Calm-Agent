#if DEBUG
import AppKit

@MainActor
enum RuntimeEventLive {
    static func run(_ folder: URL) async -> Bool {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        let previous = Diagnostics.benchmarkEvents
        Diagnostics.benchmarkEvents = []
        var checks = [String](), failures = [String](), latency = [Int]()
        let prompt = "保留现有的「入库箱数」和「出库箱数」两个项目，另建一个持续运行的项目，显示净库存（入库减出库），同时交付 stock.txt 文件，文件里只写净库存这个整数。两个原项目的值任一个变化就立即重新计算并更新文件，不要定时轮询。关闭新项目的窗口后也要继续，直到我暂停它。"
        defer {
            Diagnostics.benchmarkEvents = previous
            launcher.panel.orderOut(nil)
            launcher.commandPanel?.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            for item in model.work.snapshot.artifacts.values { item.file?.discardUnpublished() }
            trial.finish()
        }
        do {
            guard AcceptanceModel.active else { throw PipelineFailure.execution }
            model.settings.main.model = AcceptanceModel.name
            model.settings.useFast = false
            func makeSource(_ title:String, _ value:Int) throws -> UUID {
                let id = UUID()
                let markup = CardMarkup(html:"<strong data-bind='quantity'></strong><button data-action='add'>+1</button>",
                    compactHTML:"<span data-bind='quantity'></span>",css:"")
                let increment = TaskSurfaceAction(id:"add",kind:.code,code:"return {state:{quantity:String(Number(state.quantity)+1)}}")
                try model.commitTaskSurface(.init(title:title,markup:markup,fields:[],actions:[increment],
                                                 state:["quantity":String(value)]),id:id,ticket:nil)
                guard let result = model.work.view(id)?.selected else { throw PipelineFailure.presentation }
                return result
            }
            let received = Int.random(in:38...76), shipped = Int.random(in:5...25)
            let a = try makeSource("入库箱数",received), b = try makeSource("出库箱数",shipped)
            let expected = received - shipped
            model.selectChat(true,restoreFocus:false)
            try await GoalProtocolCheck.enter(prompt,model:model,launcher:launcher)
            for _ in 0..<1800 {
                if model.commandRuns.contains(where:{ $0.choice != nil }) { throw AppError.message("Unexpected strategy pause") }
                if !model.busy && model.globalRoutingTask == nil && model.pendingRoutingRequests.isEmpty && model.commandRuns.isEmpty { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            guard !model.busy, let item = model.work.snapshot.artifacts.values.first(where:{
                $0.id != a && $0.id != b && $0.file?.name == "stock.txt"
            }), let view = model.work.snapshot.views.values.first(where:{ $0.selected == item.id && $0.closed != true }),
                model.work.hasOpenView(for:a), model.work.hasOpenView(for:b),
                item.definition.runtime?.refresh?.intervalSeconds == nil else {
                throw AppError.message("No independent event-driven stock.txt result retaining both original projects.")
            }
            let id = item.id
            func read(_ artifact: WorkArtifact?) throws -> Int? {
                guard let file = artifact?.file else { return nil }
                let text = try String(contentsOf:file.existingURL(),encoding:.utf8)
                return Int(text.trimmingCharacters(in:.whitespacesAndNewlines))
            }
            func confirm(_ number:Int, _ label:String, since:Date) async throws {
                for _ in 0..<150 {
                    if try read(model.work.artifact(id)) == number {
                        let saved = WorkRepository(defaults:model.preferences).artifact(id)
                        guard try read(saved) == number else { throw PipelineFailure.execution }
                        latency.append(Int(Date().timeIntervalSince(since) * 1000))
                        checks.append(label)
                        return
                    }
                    try await Task.sleep(for:.milliseconds(30))
                }
                throw AppError.message("Document did not reflect the new public values. " + label)
            }
            try await confirm(expected,"Composer created the correct persisted document",since:Date())
            model.closeTask(view.id)
            guard model.work.view(view.id)?.closed == true else { throw PipelineFailure.presentation }
            func increment(_ source:UUID) async throws {
                guard let owner = model.work.snapshot.views.values.first(where:{ $0.selected == source && $0.closed != true }) else {
                    throw PipelineFailure.targetUnavailable
                }
                _ = try await model.checkedWorkOperation(source,action:"add",fields:[:],owner:owner.id)
            }
            let first = Date()
            try await increment(a)
            try await confirm(expected + 1,"First source changed the saved file with the window closed",since:first)
            let second = Date()
            try await increment(b)
            try await confirm(expected,"Second source changed the same project file with the window closed",since:second)
            let directory = model.work.artifact(id)?.file?.directoryID
            guard model.taskRuntime.control(id,operation:"pause") else { throw PipelineFailure.execution }
            try await increment(a)
            try await Task.sleep(for:.milliseconds(600))
            guard model.work.artifact(id)?.file?.directoryID == directory,
                  model.restoreHistoryTask(view.id,showCard:false), model.taskRuntime.control(id,operation:"resume") else {
                throw AppError.message("Pause changed the document or restore failed.")
            }
            try await confirm(expected + 1,"Pause suppressed delivery, reopening and resuming caught up",since:Date())
            let last = model.work.artifact(id)?.file?.directoryID
            model.taskRuntime.attach(id)
            try await model.taskRuntime.verify(id)
            guard model.work.artifact(id)?.file?.directoryID == last else { throw AppError.message("Duplicate delivery after reattachment.") }
            checks.append("Reattaching an unchanged subscription preserved the verified document.")
        } catch { failures.append(error.localizedDescription) }
        let states = model.work.snapshot.artifacts.values.map { item -> [String:Any] in
            ["id":item.id.uuidString,"revision":item.revision,"events":item.definition.runtime?.refresh?.events != nil,
             "delivered":item.file?.name ?? "","phase":item.runtimeState?.phase.rawValue ?? "","issue":item.runtimeIssue ?? ""]
        }
        let result: [String:Any] = ["artifacts":states,"deliveries":model.commandRuns.map { $0.agent.executionLedger.deliveryStatus },
            "reply":model.messages.last?.text ?? "","ok":failures.isEmpty,"checks":checks,"failures":failures,"request":prompt,
            "latencyMS":latency,"model":AcceptanceModel.name,"service_tier":AcceptanceModel.tier,
            "trace":Diagnostics.benchmarkEvents ?? []]
        do {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            try JSONSerialization.data(withJSONObject:result).write(to:folder.appendingPathComponent("runtime-event.json"),options:.atomic)
        } catch { return false }
        return failures.isEmpty
    }
}
#endif
