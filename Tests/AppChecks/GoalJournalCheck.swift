#if DEBUG
import Foundation
import Darwin
import AppKit

@MainActor
enum GoalJournalCheck {
    struct Fixture: Codable { let suite:String; let goals:[UUID]; let runs:[UUID]; let view:UUID }
    static func privateProject() async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".txt")
        defer {
            launcher.panel.orderOut(nil)
            launcher.commandPanel?.orderOut(nil)
            try? FileManager.default.removeItem(at:input)
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let secret = "violet-945"
        try Data(secret.utf8).write(to:input)
        model.selectChat(true,restoreFocus:false)
        try model.importAttachments([input],to:nil)
        var leaked = false, decisions = 0
        model.commandUnderstandingCheck = { turns in
            leaked = leaked || JSONText.encode(turns).contains(secret)
            return #"{"action":"task","fileUse":"processText","location":"capsule","deliveries":[{"result":"Label reader","target":"new","evidence":"project"}]}"#
        }
        model.agent.completionOverride = { turns in
            leaked = leaked || JSONText.encode(turns).contains(secret)
            decisions += 1
            guard decisions <= 2 else { throw PipelineFailure.execution }
            let data = decisions == 1 ? "'example'" : "JSON.parse(state.labels)[0]"
            let program:[String:Any] = ["html":"<button>Show</button><output></output>",
                "script":"document.querySelector('button').onclick=()=>{const label="+data+";save({seen:label});document.querySelector('output').textContent=label}",
                "valueKey":"seen","testState":["labels":"[\"example\"]","seen":"hidden"],
                "checks":[["selector":"button","expect":["seen":"example"]] as [String:Any]]]
            let args:[String:Any] = ["title":"Label reader","localTextKey":"labels","app":program,"state":["seen":"hidden"],"complete":true]
            return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(args)).call]]
        }
        try await GoalProtocolCheck.enter("Make a tool to reveal the attached label",model:model,launcher:launcher)
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty || model.commandRuns.first?.choice != nil }
        let apps = model.sideTasks.filter { $0.taskSurface?.markup.program != nil }
        guard !leaked, decisions == 2, apps.count == 1, let card = apps.first,
              let id = model.work.view(card.id)?.selected, let item = WorkRepository(defaults:model.preferences).artifact(id),
              item.definition.privateState == true, item.values["labels"] == JSONText.encode([secret]),
              !JSONText.encode(AgentContext.task(card,definition:true)).contains(secret),
              model.work.snapshot.goals.values.contains(where:{ $0.status == .completed }) else {
            let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
            let fields = events.suffix(16).map { [$0["event"],$0["name"],$0["fieldPath"]].compactMap { $0 as? String }.joined(separator:" ") }
            throw AppError.message("Private binding failed after \(decisions) decisions, \(apps.count) projects: "+fields.joined(separator:" / "))
        }
        guard let surface = card.taskSurface else { throw PipelineFailure.execution }
        let result = try await CardAppProbe.operate(surface,steps:[.init(selector:"button",expect:["seen":secret])],preview:false)
        guard result.patch["seen"] == secret, surface.hostOutputKeys.contains("labels"),
              let view = model.work.view(card.id) else { throw PipelineFailure.execution }
        try model.work.saveAppChanges(result.patch,surface:surface,view:view,item:item)
        model.closeTask(card.id)
        let reopened = AppModel(defaults:model.preferences)
        reopened.isLiveTest = true
        defer { reopened.taskClock?.invalidate(); reopened.taskRuntime.stopAll(); reopened.browser.dispose() }
        reopened.work.showView(card.id)
        try reopened.projectWorkView(card.id)
        guard let restored = reopened.work.artifact(id), let shown = reopened.work.view(card.id),
              restored.values["seen"] == secret else { throw PipelineFailure.execution }
        var stale = try reopened.surfaceForView(shown)
        guard stale.hostOutputKeys.contains("labels"), !stale.hostOutputKeys.contains("seen") else { throw PipelineFailure.execution }
        stale.boundInputKey = nil
        guard (try? reopened.work.saveAppChanges(["labels":"[]"],surface:stale,view:shown,item:restored)) == nil,
              !reopened.work.update(id,expecting:restored.revision,{ $0.values["labels"] = "[]" }) else {
            throw AppError.message("An outdated view replaced a bound original")
        }
        try reopened.work.saveAppChanges(["seen":"hidden"],surface:stale,view:shown,item:restored)
        let saved = WorkRepository(defaults:model.preferences).artifact(id)
        guard saved?.values["seen"] == "hidden", saved?.values["labels"] == JSONText.encode([secret]) else {
            throw PipelineFailure.execution
        }
    }
    static func restart(_ folder:URL) async throws {
        ModelClient.checkOutgoingBody = { _ in throw PipelineFailure.execution }
        let marker = folder.appendingPathComponent("delivery.json")
        let prior = try? JSONDecoder().decode(Fixture.self, from:Data(contentsOf:marker))
        let suite = prior?.suite ?? "orvlet.restart."+UUID().uuidString
        guard suite.hasPrefix("orvlet.restart."),UUID(uuidString:String(suite.dropFirst("orvlet.restart.".count))) != nil,
              let defaults = UserDefaults(suiteName:suite) else { throw PipelineFailure.execution }
        Diagnostics.storage = defaults
        let model = AppModel(defaults:defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        model.settings.messageSound = .silent
        model.predictionEngine.enabled = false
        if prior != nil { model.loadSideTasks() }
        let launcher = GoalProtocolCheck.launcher(model)
        defer { launcher.commandPanel?.orderOut(nil); launcher.panel.orderOut(nil) }
        var supplied = false, calls = 0
        if let prior {
            guard let id = prior.goals.first, let work = model.work.snapshot.goals[id] else { throw PipelineFailure.execution }
            print("reopened", work.status.rawValue, "goal fields",try (JSONSerialization.jsonObject(with:JSONEncoder().encode(work)) as? [String:Any])?.keys.sorted() ?? [])
            guard work.status == .partial else { throw PipelineFailure.execution }
        }
        model.commandUnderstandingCheck = { turns in
            if let prior {
                let id = prior.goals[0].uuidString
                guard JSONText.encode(turns).contains(id) else { throw AppError.message("No pending goal in command context") }
                supplied = true
                return JSONText.encode(["action":"task","resumeGoal":id,"location":"capsule"])
            }
            return #"{"action":"task","location":"capsule","deliveries":[{"result":"west.txt with 27","evidence":"file","filename":"west.txt"},{"result":"east.txt with 81","evidence":"file","filename":"east.txt"}]}"#
        }
        model.agent.completionOverride = { _ in
            calls += 1
            guard let run = RequestRun.current ?? model.commandRuns.first else { throw PipelineFailure.execution }
            let ledger = run.agent.executionLedger
            if prior == nil, calls == 2 {
                guard ledger.fulfilled[0] != nil, let file = model.work.snapshot.artifacts.values.compactMap(\.file).first,
                      try Data(contentsOf:file.existingURL()) == Data("27".utf8) else { throw AppError.message("Missing first receipt") }
                let views = run.publishedViewIDs.compactMap { model.work.view($0) }
                guard !views.isEmpty else { throw PipelineFailure.presentation }
                try model.work.confirmDelivery(of:views)
                let url = try file.existingURL()
                try Data("72".utf8).write(to:url,options:.atomic)
                let accepted = (try? model.work.confirmDelivery(of:views)) != nil
                try Data("27".utf8).write(to:url,options:.atomic)
                try model.work.confirmDelivery(of:views)
                guard !accepted else { throw AppError.message("A same-size replacement reused a receipt") }
                let f = Fixture(suite:suite,goals:[run.goalID],runs:[run.runID],view:file.directoryID)
                try JSONEncoder().encode(f).write(to:marker,options:.atomic)
                guard defaults.synchronize() else { throw PipelineFailure.execution }
                _exit(73)
            }
            guard calls == 1, prior == nil || (supplied && run.goalID == prior?.goals.first && ledger.fulfilled[0] != nil && ledger.fulfilled[1] == nil)
                else { throw AppError.message("Wrong pending deliveries") }
            let args:[String:Any] = ["filename":prior == nil ? "west.txt":"east.txt","goal":prior == nil ? 0:1,
                                    "code":prior == nil ? "return {content:'27'}":"return {content:'81'}","complete":prior != nil]
            return ["tool_calls":[RequestStep(tool:"write_document",arguments:JSONText.encode(args)).call]]
        }
        model.selectChat(true,restoreFocus:false)
        try await GoalProtocolCheck.enter(prior == nil ? "Record west 27 and east 81 in separate files" : "Finish the two station records",model:model,launcher:launcher)
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty || model.commandRuns.first?.choice != nil }
        let files = model.work.snapshot.artifacts.values.compactMap(\.file)
        guard let prior, calls == 1, files.count == 2,
              model.work.snapshot.goals[prior.goals[0]]?.status == .completed,
              let first = files.first(where:{$0.directoryID == prior.view}), let second = files.first(where:{$0.name == "east.txt"}),
              try Data(contentsOf:first.existingURL()) == Data("27".utf8), try Data(contentsOf:second.existingURL()) == Data("81".utf8)
        else {
            let events = defaults.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
            throw AppError.message("calls=\(calls) offered=\(supplied) files=\(files.count) "+events.suffix(12).map { [$0["event"],$0["name"],$0["fieldPath"]].compactMap { $0 as? String }.joined(separator:" ") }.joined(separator:" / "))
        }
        print("verified original file and new file after process death")
        try await privateProject()
        print("verified private local text in WebKit, rejection of an unread binding and a repaired delivery")
        defaults.removePersistentDomain(forName:suite)
    }
    static func run(_ folder:URL) async throws {
        let file = folder.appendingPathComponent("restart.json")
        if !FileManager.default.fileExists(atPath:file.path) {
            let name = "orvlet.journal.check."+UUID().uuidString
            let defaults = UserDefaults(suiteName:name)!, repo = WorkRepository(defaults:defaults)
            let timer = try SideTask.countdown(seconds:1100,title:"synthetic",receivedAt:Date())
            let fixture = Fixture(suite:name,goals:(0..<4).map{ _ in UUID() },runs:(0..<4).map{ _ in UUID() },view:timer.id)
            try JSONEncoder().encode(fixture).write(to:file,options:.atomic)
            for i in 0..<4 {
                repo.begin(goalID:fixture.goals[i],runID:fixture.runs[i],request:"Synthetic crash boundary \(i)")
                _ = try repo.reserveEffect(runID:fixture.runs[i],operation:"fixture",newViews:i == 0 || i == 1 ? [timer.id] : i == 2 ? [UUID()] : nil,wholeGoal:i == 0 || i == 2)
            }
            _ = repo.syncNative(timer,goalID:fixture.goals[0]); repo.save()
            // Last goal has a returned intermediate step, never a claim of final delivery.
            let token = repo.snapshot.attempts[fixture.runs[3]]!.effects!.keys.first!
            repo.settleEffect(runID:fixture.runs[3],token:token,state:.returned)
            guard defaults.synchronize() else { throw PipelineFailure.execution }
            _exit(73)
        }
        let f = try JSONDecoder().decode(Fixture.self,from:Data(contentsOf:file))
        guard f.suite.hasPrefix("orvlet.journal.check."),UUID(uuidString:String(f.suite.dropFirst("orvlet.journal.check.".count))) != nil else { throw PipelineFailure.execution }
        let defaults = UserDefaults(suiteName:f.suite)!
        defer { defaults.removePersistentDomain(forName:f.suite); defaults.synchronize() }
        let restored = WorkRepository(defaults:defaults,recoverInterrupted:true)
        let statuses = f.goals.map { restored.snapshot.goals[$0]?.status.rawValue ?? "" }
        let artifacts = restored.snapshot.artifacts.count
        guard statuses == ["completed","waiting","waiting","partial"], artifacts == 1, restored.view(f.view) != nil else { throw AppError.message("Crash recovery states: "+statuses.joined(separator:",")) }
        let twice = WorkRepository(defaults:defaults,recoverInterrupted:true)
        guard twice.snapshot.artifacts.count == artifacts, twice.snapshot.attempts.count == 4 else { throw PipelineFailure.execution }
        guard let lateID = twice.snapshot.attempts[f.runs[2]]?.effects?.values.first?.newViews?.first else { throw PipelineFailure.execution }
        let later = SideTask(id:lateID,kind:.timer,title:"late local destination")
        _ = twice.syncNative(later,goalID:f.goals[2]); twice.save()
        let again = WorkRepository(defaults:defaults,recoverInterrupted:true)
        guard again.snapshot.goals[f.goals[2]]?.status == .completed,
              again.snapshot.goals[f.goals[1]]?.status == .waiting else { throw PipelineFailure.execution }
        let trial = FreshExperiment(); defer { trial.finish() }
        let run = RequestRun(model:trial.model), context = ToolExecutionContext()
        var sent = 0, reads = 0, afterDeadline = false
        let receipt = try await RequestRun.$current.withValue(run) {
            try await ToolExecutionScope.$current.withValue(context) {
                sent += 1; context.effectStarted = true
                return try await EffectConfirmation.observe(seconds:0.12,interval:.milliseconds(40)) { () -> String? in
                    reads += 1
                    if run.observingIssuedEffect { afterDeadline = true; return "external-receipt" }
                    return nil
                }
            }
        }
        guard sent == 1, reads > 1, afterDeadline, receipt == "external-receipt", !run.observingIssuedEffect else { throw PipelineFailure.execution }
        let invalid = TaskSurface(title:"synthetic",markup:CardMarkup(html:"",css:""),fields:["x","x"],actions:[],state:[:])
        do { _ = try invalid.validated(formInputs:true); throw PipelineFailure.execution }
        catch let error as ToolArgumentError {
            guard error.path == "$.form.inputs[1].key" else { throw PipelineFailure.execution }
        }
        let evidence:[String:Any] = ["statuses":statuses,"restoredArtifacts":artifacts,"secondLaunchAttempts":twice.snapshot.attempts.count,"lateReceipt":receipt,"writes":sent,"reads":reads,"lateLocalReconciled":true,"externalStillWaiting":true,"repairPath":"$.form.inputs[1].key"]
        try JSONSerialization.data(withJSONObject:evidence,options:.prettyPrinted).write(to:folder.appendingPathComponent("fault-result.json"),options:.atomic)
    }
}
#endif
