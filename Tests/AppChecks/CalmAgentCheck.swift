#if DEBUG
import Foundation

@MainActor
enum CalmAgentCheck {
    static func run(verify: (Bool, String) throws -> Void) async throws {
        let suite = FreshExperiment.newSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        func dispose(_ instance: AppModel) {
            instance.taskClock?.invalidate()
            instance.taskRuntime.stopAll()
            instance.stopReminderRepeats()
            instance.browser.dispose()
        }
        defer { dispose(model) }
        var counter = try EverydayCard.counter.surface(title: "Cups", chinese: false)
        counter.state["total"] = "27"
        let result = try model.work.retain(title: "Cups", values: counter.state, definition: WorkDefinition(surface: counter),
            design: WorkDesign(markup: counter.markup, preset: counter.preset), goalID: nil)
        let viewID = UUID()
        try model.work.putView(WorkView(id: viewID, artifacts: [result], selected: result, layout: .single, title: "Cups"))
        try model.projectWorkView(viewID)
        guard let index = model.sideTasks.firstIndex(where: { $0.id == viewID }) else { throw PipelineFailure.execution }
        let method = UUID()
        model.sideTasks[index].interfaceRecipeID = method
        model.sideTasks[index].intent = "Count cups"
        var web = SideTask(kind: .web, title: "Page")
        web.playing = true
        let event = SideTask(kind: .calendar, title: "Demo")
        let note = SideTask(kind: .result, title: "Keep")
        model.sideTasks += [web, event, note]
        model.commitNativeChanges()
        var shelf = SavedTaskList()
        let records = shelf.read(defaults.data(forKey: "sideTasks.v1") ?? Data())
        try verify(records.map(\.id) == [note.id], "Only standalone cards remain in the shelf archive")
        let restored = AppModel(defaults: defaults)
        defer { dispose(restored) }
        restored.isLiveTest = true
        restored.loadSideTasks()
        let card = restored.sideTasks.first { $0.id == viewID }
        try verify(card?.interfaceRecipeID == method && card?.intent == "Count cups"
            && restored.work.view(viewID)?.selected == result, "Generated views restore metadata and the original binding")
        try verify(restored.work.artifact(result)?.values == counter.state && card?.liveValues?["total"] == "27"
            && card?.liveValues?["journalRecent"] == "[]", "View journal rows stay separate from persisted counter values")
        guard let pageID = restored.work.view(web.id)?.selected else { throw PipelineFailure.execution }
        try verify(restored.sideTasks.first(where: { $0.id == web.id })?.playing == false
            && restored.work.artifact(pageID)?.native?.playing == false
            && restored.work.artifact(pageID)?.values["mediaPlaying"] == "false"
            && restored.sideTasks.first(where: { $0.id == event.id })?.hidden == false,
            "Restoring calendar and browser resources keeps the calendar visible and playback stopped")

        model.isLiveTest = true
        let agent = model.agent
        agent.nativeRequestActive = true
        agent.currentRequest = "Tea for a minute"
        agent.loadedToolFamilies = ["timer"]
        let names = Set(AgentToolName.allCases.map(\.rawValue))
        try verify(Set(AgentToolRegistry.parameters.keys) == names &&
            names.count == AgentToolRegistry.definitions.count, "One schema per executable capability")
        let valid = RequestStep(tool: "timer_start", arguments: #"{"seconds":60,"authorization":"confirmed"}"#).call
        let invalid = RequestStep(tool: "timer_start", arguments: #"{"seconds":60,"authorization":"unsure"}"#).call
        do {
            _ = try agent.prepareBatch([valid, invalid], tools: agent.offeredTools(for: agent.requestIntent))
            throw PipelineFailure.execution
        } catch let error as ToolArgumentError where error.path == "$.authorization" {}
        try verify(!agent.executionLedger.hasEffects && !model.sideTasks.contains { $0.kind == .timer },
            "A later unauthorized action prevents the whole batch from starting")
        let hidden = try? agent.prepareBatch([valid], tools: [])
        try verify(hidden == nil, "A newly available tool cannot authorize an earlier turn")
        let batch = try agent.prepareBatch([valid], tools: agent.offeredTools(for: agent.requestIntent))
        let other = RequestRun(model: model)
        other.agent.nativeRequestActive = true
        do {
            _ = try await other.agent.execute(batch.steps[0].action)
            throw PipelineFailure.execution
        } catch is CancellationError {}
        agent.steer("Cancel that")
        do {
            _ = try await agent.execute(batch.steps[0].action)
            throw PipelineFailure.execution
        } catch is CancellationError {}
        try verify(!model.sideTasks.contains { $0.kind == .timer }, "A prepared plan cannot execute across revisions")

        var template = SideTask(kind: .workspace, title: "Cups")
        counter.markup.interfaceLanguage = model.settings.preferredInterfaceLanguage
        template.markup = counter.markup
        template.taskSurface = counter
        template.taskSurface?.state = ["total": "983726"]
        model.interfaceMemory.remember(template, purpose: "Count cups")
        let original = try model.interfaceMemory.version(template.id.uuidString)
        var second = template
        second.id = UUID()
        second.interfaceRecipeID = template.id
        second.taskSurface?.state = ["total": "4"]
        model.interfaceMemory.remember(second, purpose: "Reuse")
        let stored = try model.interfaceMemory.recipe(template.id.uuidString)
        let unchanged = try model.interfaceMemory.version(template.id.uuidString)
        try verify(stored.surface?.state.isEmpty == true && original == unchanged,
                   "A new instance cannot overwrite the original method or retain its previous values")
        let form = TaskForm(inputs:[.init(key:"length",label:"Length",kind:"number")],
            outputs:[.init(key:"area",label:"Area")],buttons:[.init(action:"compute",label:"Calculate")],compactKey:"area")
        var layout = try form.markup()
        layout.interfaceLanguage = model.settings.preferredInterfaceLanguage
        var square = SideTask(kind:.workspace,title:"Square area")
        square.taskSurface = TaskSurface(title:square.title,markup:layout,fields:["length"],
            actions:[.init(id:"compute",kind:.code,code:"return {state:{area:String(Number(input.length)**2)}}")],
            state:["length":"3","area":"9"],checks:[.init(action:"compute",input:["length":"5"],expected:["area":"25"])])
        square.markup = layout
        try model.commitTaskSurface(square.taskSurface!,id:square.id,ticket:nil)
        guard let projected = model.sideTasks.first(where:{ $0.id == square.id }) else { throw PipelineFailure.presentation }
        model.interfaceMemory.remember(projected,purpose:"Calculate the area for a side length")
        let compound = RequestRun(model:model,forceNewTask:true)
        let originalViews = Set(model.sideTasks.map(\.id))
        try await RequestRun.$current.withValue(compound) {
            compound.agent.nativeRequestActive = true
            let before = Set(model.work.snapshot.artifacts.keys)
            var rejectedImplicitAction = false
            do {
                _ = try await compound.agent.executeWorkspaceTool("reuse_saved_ui",[
                    "id":square.id.uuidString,"state":["length":"4"],"complete":false],revision:compound.agent.steeringRevision)
            } catch is AppError { rejectedImplicitAction = true }
            try verify(rejectedImplicitAction && before == Set(model.work.snapshot.artifacts.keys),
                       "An incomplete intermediate request cannot infer an executable handler from the only button")
            let first = try await compound.agent.executeWorkspaceTool("reuse_saved_ui",[
                "id":square.id.uuidString,"state":["length":"4"],"initialize":"compute","complete":false],revision:compound.agent.steeringRevision)
            guard let id = first["result"] as? String else { throw AppError.message("Missing intermediate result: " + JSONText.encode(first)) }
            let next = try await compound.agent.executeWorkspaceTool("run_code",[
                "code":"return {state:{double:String(Number(input.count)*2)}}",
                "resultBindings":[["name":"count","result":id,"key":"area"]]],revision:compound.agent.steeringRevision)
            let values = (next["result"] as? [String:Any])?["state"] as? [String:Any]
            try verify(values?["double"] as? String == "32" && !compound.awaitingPresentation
                && Set(model.sideTasks.map(\.id)) == originalViews,
                "A saved method supplies fresh state to another program without opening a card or finishing the goal")
        }
        for _ in 0..<17 {
            var item = template
            item.id = UUID()
            model.interfaceMemory.remember(item, purpose: "Counter")
        }
        let reopened = InterfaceMemory(defaults: defaults)
        try verify(reopened.recipes.contains { $0.id == template.id },
                   "Saved tools survive more than sixteen later saves and relaunch")
        if var api = BundledMethods.recipes.compactMap(\.surface).first(where: { $0.apiData != nil }) {
            api.apiData?.inputs = ["sample": "private value"]
            try verify(SavedMethod.definition(api).apiData?.inputs == ["sample": ""],
                       "Reusable API definitions preserve field names without retaining input values")
        }
        model.deliverReply("Answer", kind: .information, taskID: note.id)
        let visible = model.feedback?.id
        model.deliverReply("Ready", kind: .success, taskID: viewID)
        try verify(visible != nil && model.feedback?.id == visible, "A ready tool cannot dismiss another task's answer")
        model.work.closeView(viewID)
        model.deliverReply("Late", kind: .information, taskID: viewID)
        try verify(model.feedback?.id == visible && model.messages.last?.text == "Late",
            "Late replies to closed views stay in history without grabbing attention")
        model.dismissFeedback()
        let policy = AttentionPolicy(closed: false, reading: true, represented: false)
        try verify(policy.reply(.failure) == .history && policy.reply(.needsInput) == .prompt
            && policy.reminder(nativeAlarmHasView: false, restoring: true, briefSlotTaken: false,
                               waitsForBriefSlot: false) == .restore,
            "Visible conversations stay quiet, required input remains actionable and restored alarms do not replay")
    }
}
#endif
