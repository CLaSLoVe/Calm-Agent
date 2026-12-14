#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum PartialDeliveryLive {
    static func run(_ folder: URL) async -> Bool {
        let trial = FreshExperiment(), model = trial.model, focus = BackgroundFocusCheck()
        let panel = ShellPanel(contentRect:NSRect(x:-18500,y:-18500,width:500,height:380),
                               styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let before = Int.random(in:31...79), add = Int.random(in:11...29), viewID = UUID()
        let prompt = "请在现有的「印样登记」里输入本批张数 \(add)，点一次「登记」更新累计张数。然后把更新后的累计张数单独导出成一个能打开的 txt 文件，文件里只要这个数字，文件名自定。"
        var report: [String:Any] = ["prompt":prompt, "initial":before, "expected":before + add]
        var checks = [String:Bool](), attempts = [String](), interrupted = false, paused = false
        let oldEvents = Diagnostics.benchmarkEvents
        Diagnostics.benchmarkEvents = []
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                if case .exchange(_,let options) = model.dialogue, let id = options.first?.decision {
                    paused = true
                    model.resolveStrategyChoice(id,accept:false)
                }
                try? await Task.sleep(for:.milliseconds(100))
            }
        }
        defer {
            watcher.cancel()
            ToolExecutionContext.beforeExecutionCheck = nil
            Diagnostics.benchmarkEvents = oldEvents
            panel.orderOut(nil)
            for file in model.sideTasks.compactMap(\.workFile) { file.discardUnpublished() }
            trial.finish()
        }
        do {
            let form = TaskForm(inputs:[.init(key:"batch",label:"本批张数",kind:"number")],
                outputs:[.init(key:"total",label:"累计张数")],buttons:[.init(action:"register",label:"登记")],
                compactSubject:"印样登记",compactKey:"total")
            let surface = TaskSurface(title:"印样登记",markup:try form.markup(),fields:["batch"],
                actions:[.init(id:"register",kind:.code,code:"return {state:{total:Number(state.total)+Number(input.batch)}}")],
                state:["batch":"0","total":String(before)])
            try model.commitTaskSurface(surface,id:viewID,ticket:nil)
            guard let id = model.work.view(viewID)?.selected, let original = model.work.artifact(id) else {
                throw PipelineFailure.execution
            }
            // A single operation persists both its pending status and its committed values.
            let signal = model.work.runtimeChange
            var totals = [String(before)]
            model.work.runtimeChange = { [weak model] changed in
                signal?(changed)
                guard changed == id, let value = model?.work.artifact(id)?.values["total"], value != totals.last else { return }
                totals.append(value)
            }
            defer { model.work.runtimeChange = signal }
            ToolExecutionContext.beforeExecutionCheck = { name in
                attempts.append(name)
                guard !interrupted, name == "write_document" || name == "publish_files" else { return }
                interrupted = true
                let ledger = RequestRun.current?.agent.executionLedger
                checks["partialBeforeFailure"] = ledger?.fulfilled.count == 1 && ledger?.complete == false &&
                    ledger?.fulfilled.values.first?.artifact?.artifact == id &&
                    model.work.artifact(id)?.values["total"] == String(before + add)
                report["partial"] = ledger?.deliveryStatus
                throw ToolArgumentError(path:name == "write_document" ? "$.filename" : "$.files",
                                        issue:"The chosen destination name is unavailable. Nothing was written. Choose another filename.")
            }
            model.openTaskConversation(viewID)
            model.commandPanelVisible = true
            let host = NSHostingView(rootView:CommandWindowView(model:model))
            host.sizingOptions = []
            panel.contentView = host
            panel.orderBack(nil)
            try await Task.sleep(for:.milliseconds(150))
            host.layoutSubtreeIfNeeded()
            guard let field = model.composerField, panel.makeFirstResponder(field),
                  let editor = field.currentEditor() as? NSTextView else { throw PipelineFailure.presentation }
            editor.insertText(prompt,replacementRange:editor.selectedRange())
            guard model.command == prompt,
                  field.control(field,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))) else {
                throw PipelineFailure.presentation
            }
            await model.dialogueJob?.value
            let runs = model.commandRuns
            for run in runs { await run.job?.value }
            let saved = WorkRepository(defaults:model.preferences)
            let files = try model.sideTasks.flatMap { task -> [URL] in
                var urls = try model.attachments(for:task.id).map { try model.attachmentURL($0) }
                if let file = task.workFile { urls.append(try file.existingURL()) }
                return urls
            }
            let content = try files.map { try String(contentsOf:$0,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines) }
            report["contents"] = content
            report["files"] = files.map(\.lastPathComponent)
            report["final"] = runs.map { $0.agent.executionLedger.deliveryStatus }
            report["completion"] = runs.map { $0.completion.goal.rawValue }
            report["reply"] = model.messages.last?.text
            report["stored"] = saved.artifact(id)?.values
            report["observedTotals"] = totals
            let proof = runs.first?.agent.executionLedger.fulfilled.values.compactMap(\.artifact).first
            checks["sameProjectChangedOnce"] = saved.view(viewID)?.selected == id &&
                totals == [String(before),String(before + add)] && proof?.artifact == id &&
                proof?.revision == saved.artifact(id)?.revision && (proof?.revision ?? 0) > original.revision &&
                saved.artifact(id)?.values["total"] == String(before + add)
            checks["oneReadableExport"] = content == [String(before + add)] && files.first?.pathExtension.lowercased() == "txt"
            checks["injectedFailure"] = interrupted
            checks["verifiedBoth"] = runs.count == 1 && runs.first?.completion.goal == .completed &&
                runs.first?.agent.executionLedger.fulfilled.count == 2 &&
                model.messages.last?.receipt.flatMap { saved.snapshot.goals[$0.goal]?.status } == .completed
        } catch { report["error"] = error.localizedDescription }
        checks["noIntervention"] = !paused
        checks["noFocusChange"] = !focus.tookFocus && !panel.isKeyWindow
        report["checks"] = checks
        report["attempts"] = attempts
        report["events"] = (Diagnostics.benchmarkEvents ?? []).filter {
            ["round","model_request","structured_repair","decision_retry","tool_error","effect_receipt","goal_completion"].contains($0["event"] as? String ?? "")
        }.map { $0.filter { ["event","stage","name","model","reason","tools","goal","category","fieldPath"].contains($0.key) } }
        let ok = report["error"] == nil && checks.values.allSatisfy { $0 }
        report["ok"] = ok
        do {
            try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys])
                .write(to:folder.appendingPathComponent("partial-delivery.json"),options:.atomic)
        } catch { return false }
        return ok
    }
}
#endif
