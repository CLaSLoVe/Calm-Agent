#if DEBUG
import Foundation

@MainActor
enum LocalCardRevisionCheck {
    private static func selectedApp(verify: (Bool, String) throws -> Void) async throws {
        let trial = FreshExperiment()
        defer { trial.finish() }
        let model = trial.model
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        let program = CardProgram(html:"<button>Plot</button>", script:"document.querySelector('button').onclick=()=>save({scale:'2'})",
            valueKey:"scale", checks:[.init(selector:"button", expect:["scale":"2"])])
        var card = SideTask(kind:.workspace, title:"Chart")
        card.markup = try program.markup()
        card.taskSurface = TaskSurface(title:card.title, markup:try program.markup(), fields:[], actions:[], state:["scale":"1"])
        let other = SideTask(kind:.workspace, title:"Other chart")
        model.sideTasks = [other, card]
        model.openTaskConversation(card.id)
        let snapshot = CommandSnapshot(model, owner:card.id, forced:false)
        let goal = GoalSubmission(request:"太丑了，改的好看点", history:[])
        guard let handle = snapshot.targets.first(where:{ $0.value.id == card.id })?.key,
              let otherHandle = snapshot.targets.first(where:{ $0.value.id == other.id })?.key else { throw PipelineFailure.execution }
        model.commandUnderstandingCheck = { _ in JSONText.encode(["action":"task","deliveries":[["result": "Edit card", "evidence": "effect"]],"target":handle] as [String:Any]) }
        let edit = try await goal.firstStep(in:model, snapshot:snapshot)
        let selected = try snapshot.resolve(edit, in:model)
        try verify(selected == card.id && edit.newInstance != true, "A conversation edit preserves the model-selected project")
        model.commandUnderstandingCheck = { _ in #"{"action":"task","deliveries":[{"result":"New tool","evidence":"project","target":"new"}]}"# }
        let separate = try await GoalSubmission(request:"Make a separate copy",history:[]).firstStep(in:model,snapshot:snapshot)
        try verify(separate.newInstance == true && separate.target == nil, "An independent request does not overwrite the open project")
        model.commandUnderstandingCheck = { _ in JSONText.encode(["action":"task","deliveries":[["result": "Edit selected card", "evidence": "effect"]],"target":otherHandle] as [String:Any]) }
        let otherEdit = try await GoalSubmission(request:goal.request,history:[]).firstStep(in:model,snapshot:snapshot)
        let otherID = try snapshot.resolve(otherEdit,in:model)
        try verify(otherID == other.id, "The same request follows a different model-selected destination despite the source conversation")
        model.sideTasks.removeAll { $0.id == other.id }
        try verify((try? snapshot.resolve(otherEdit,in:model)) == nil, "A stale selection cannot fall back to the open project")
        var executed = false
        model.commandUnderstandingCheck = { _ in throw URLError(.notConnectedToInternet) }
        model.agent.completionOverride = { _ in
            executed = true
            throw PipelineFailure.execution
        }
        model.command = goal.request
        model.sendCommand()
        await model.dialogueJob?.value
        try verify(!executed && model.commandRuns.isEmpty && model.retryHint == goal.request &&
                   model.sideTasks.map(\.id) == [card.id] && model.sideTasks.first?.taskSurface?.markup == card.taskSurface?.markup &&
                   model.sideTasks.first?.taskSurface?.state == card.taskSurface?.state,
                   "An unavailable model preserves the draft and cannot act on the sole remaining card")
        model.cancelDialogue()
        model.agent.completionOverride = nil
        model.selectChat(false)
        let run = RequestRun(model:model, submission:goal)
        run.context = TaskRequestContext(input:goal.request,receivedAt:.now,startPolicy:.interfaceFirst,
                                         submittedTaskID:card.id,owner:.workspace(card.id))
        try RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.activeTaskID = card.id
            agent.nativeRequestActive = true
            try agent.executionLedger.declare([.init(result:"Edit card",evidence:.effect)])
            let menu = agent.offeredTools(for:agent.requestIntent)
            let revise = RequestStep(tool:"manage_task",arguments:#"{"operation":"revise_view","instruction":"Update layout"}"#)
            let end = RequestStep(tool:"manage_task",arguments:#"{"operation":"end","action":"cancel"}"#)
            try verify((try? agent.prepareBatch([revise.call], tools:menu)) == nil &&
                       (try? agent.prepareBatch([end.call], tools:menu)) != nil,
                       "A programmable card cannot enter the host layout editor, but cancellation remains available")
            let proposal: [String:Any] = ["title":"Chart","appEdit":["edits":[["part":"html","find":"Plot","replace":""]]]]
            agent.failedStep = FailedStep(name:"present_ui", arguments:proposal)
            _ = try agent.recover(CardLayoutFailure.controls, tool:"present_ui", arguments:proposal)
            let repair = RequestStep(tool:"repair_step",arguments:#"{"changes":{"$.appEdit.edits[0].replace":"Draw"}}"#)
            let batch = try agent.prepareBatch([repair.call], tools:agent.offeredTools(for:agent.requestIntent))
            let appEdit = batch.steps.first?.input["appEdit"] as? [String:Any]
            let edits = appEdit?["edits"] as? [[String:String]]
            try verify(edits?.first?["replace"] == "Draw" && batch.steps.first?.action.tool == .presentUi,
                       "A rejected layout allows the corrected draft through the same editor")
            do { _ = try agent.recover(CardLayoutFailure.rendering, tool:"present_ui",arguments:proposal); throw PipelineFailure.execution }
            catch is RecoveryLimit {}
        }
    }

    static func run(verify: (Bool, String) throws -> Void) async throws {
        try await CommandRevisionCheck.run(verify:verify)
        try await selectedApp(verify:verify)
        let suite = FreshExperiment.newSuite()
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.interfaceLanguage = "English"
        model.predictionEngine.enabled = false
        defer {
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
        }
        let id = UUID()
        let form = TaskForm(inputs: [.init(key: "quantity", label: "Quantity", kind: "number")],
            outputs: [.init(key: "amount", label: "Amount")], buttons: [.init(action: "apply", label: "Apply")],
            compactSubject: "Units", compactKey: "amount")
        let old = "return {state:{amount:Number(input.quantity)*2}}"
        let new = "return {state:{amount:Number(input.quantity)*3}}"
        let initial = TaskSurface(title: "Units", markup: try form.markup(), fields: ["quantity"],
            actions: [.init(id: "apply", kind: .code, code: old)],
            state: ["quantity": "11", "amount": "22", "note": "kept"])
        try model.commitTaskSurface(initial, id: id, ticket: nil)
        guard let key = model.work.view(id)?.selected else { throw PipelineFailure.execution }
        let count = model.work.snapshot.artifacts.count
        let originalRevision = model.work.artifact(key)!.revision
        do {
            guard let full = AgentToolRegistry.definitions.first(where: {
                ($0["function"] as? [String:Any])?["name"] as? String == "present_ui"
            }) else { throw PipelineFailure.execution }
            func editFields(_ tool:[String:Any]) throws -> [String:Any] {
                guard let function = tool["function"] as? [String:Any],
                      let parameters = function["parameters"] as? [String:Any],
                      let properties = parameters["properties"] as? [String:Any],
                      properties["state"] != nil,
                      let edit = properties["appEdit"] as? [String:Any],
                      let fields = edit["properties"] as? [String:Any] else { throw PipelineFailure.execution }
                return fields
            }
            let fresh = try editFields(AgentToolRegistry.editMenu(full, interactions:[]))
            let interactive = try editFields(AgentToolRegistry.editMenu(full, interactions:["adjust"]))
            let repair = try editFields(full)
            try verify(fresh["base"] == nil && interactive["base"] == nil && fresh["edits"] != nil &&
                       interactive["checks"] != nil && repair["base"] != nil,
                       "Published edits can declare new saved keys and verify interactions without referring to a nonexistent draft")
            let binding = DeliveryGoal.Binding(artifact:key,revision:originalRevision)
            let invalid = DeliveryGoal(result:"Update units",evidence:.effect,target:"t0",operation:"multiply units by three")
            let valid = DeliveryGoal(result:"Apply units",evidence:.effect,target:"t0",operation:"apply")
            let allowed = try valid.bound(in:model.work) { _ in binding }
            try verify(allowed.binding == binding && (try? invalid.bound(in:model.work) { _ in binding }) == nil &&
                       model.work.artifact(key)?.revision == originalRevision,
                       "Reject a descriptive operation before locking a project effect while retaining real actions")
        }
        let run = RequestRun(model: model, submission: GoalSubmission(request: "Change the calculation", history: []))
        run.context = TaskRequestContext(input: "Change the calculation", receivedAt: .now, startPolicy: .interfaceFirst,
            submittedTaskID: id, owner: .workspace(id))
        try await RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.activeTaskID = id
            agent.nativeRequestActive = true
            try agent.executionLedger.declare([.init(result:"Change the calculation",evidence:.project,target:"t0",binding:.init(artifact:key,revision:originalRevision))])
            agent.currentRequest = "Change the calculation"
            agent.interfaceTicket = model.beginTaskRevision(id, .interface)
            defer { if let ticket = agent.interfaceTicket { model.taskRevisions.finish(ticket) } }

            agent.completionOverride = { _ in ["content": #"{"needsExecution":true,"missingCapability":"updated calculation"}"#] }
            var redirected = false
            do {
                _ = try await agent.executeWorkspaceTool("manage_task", ["operation": "revise_view", "instruction": "Change the calculation"],
                    revision: agent.steeringRevision)
            } catch is InterfaceNeedsExecution { redirected = true }
            agent.completionOverride = nil
            try verify(redirected && agent.interfaceTicket.map(model.accepts) == true,
                "A layout probe can hand off to an executable edit without invalidating its ticket")

            func present(_ draft: [String: Any]) async throws {
                _ = try await agent.executeWorkspaceTool("present_ui", ToolContract.arguments("present_ui", draft),
                    revision: agent.steeringRevision)
            }
            let proposal: [String: Any] = [
                "title": "Units", "state": ["quantity": "0", "amount": "0"], "initialize": "apply",
                "actions": [["id": "apply", "kind": "code", "code": new]],
                "checks": [["action": "apply", "input": ["quantity": "4"], "expected": ["amount": "12"]]],
            ]
            var broken = proposal
            broken["checks"] = [["action": "apply", "input": ["quantity": "4"], "expected": ["amount": "13"]]]
            var rejected = false
            do { try await present(broken) } catch { rejected = true }
            try verify(rejected && model.work.artifact(key)?.values == initial.state &&
                model.work.artifact(key)?.definition.actions.first?.code == old && model.work.snapshot.artifacts.count == count,
                "Failed initialization checks leave the original program and data intact without a duplicate result")
            var intermediate = proposal
            intermediate["complete"] = false
            _ = try await agent.execute("present_ui", intermediate, goal:0)
            _ = try await agent.execute("control_task", ["operation": "inspect"])
            let result = try await agent.execute("finish", ["outcome": "verified"])
            guard let proof = agent.lastToolVerification else { throw PipelineFailure.execution }
            try agent.prepareDelivery(proof.reply, run: run)
            model.deliverReply(proof.reply, kind: .success, verification: proof)
            try verify(result["verified"] as? Bool == true && run.completion.goal == .completed &&
                model.feedback == nil && run.publishedViewIDs == [id] && model.work.artifact(key)?.revision == originalRevision + 1,
                "A verified in-place edit survives inspection and closes once without another write or a popup")
            try verify(model.work.view(id)?.selected == key && model.work.artifact(key)?.values["quantity"] == "11" &&
                model.work.artifact(key)?.values["amount"] == "33" && model.work.artifact(key)?.values["note"] == "kept" &&
                model.work.snapshot.artifacts.count == count,
                "A full proposal without a patch flag changes behavior on the existing result using the actual input")

            var draft: [String: Any] = ["title": "Older title", "patch": true]
            guard let stale = try LocalCardPatch(&draft, agent: agent) else { throw PipelineFailure.execution }
            let candidate = try JSONDecoder().decode(TaskSurface.self, from: JSONSerialization.data(withJSONObject: draft))
            await model.performWorkAction(viewID: id, action: "apply", fields: ["quantity": "7"])?.value
            var conflict = false
            do { _ = try stale.commit(candidate, agent: agent) } catch { conflict = true }
            let reopened = WorkRepository(defaults: defaults)
            try verify(conflict && reopened.artifact(key)?.values["amount"] == "21" &&
                reopened.artifact(key)?.title == "Units" && reopened.design(key)?.previousLocalVersion?.definition.actions.first?.code == old,
                "A concurrent action wins over a stale edit, and the old program survives reopening")
            try await present(["title": "Units", "restorePrevious": true])
            try verify(model.work.artifact(key)?.values["quantity"] == "7" && model.work.artifact(key)?.values["amount"] == "21",
                "Restoring the program retains later user input and computed data")
            await model.performWorkAction(viewID: id, action: "apply", fields: ["quantity": "8"])?.value
            try verify(model.work.artifact(key)?.values["amount"] == "16" && model.work.view(id)?.selected == key,
                "The original handler runs again on the same card after undo")

            var edit: [String: Any] = ["title": "Draft", "patch": true]
            guard let patch = try LocalCardPatch(&edit, agent: agent) else { throw PipelineFailure.execution }
            let surface = try JSONDecoder().decode(TaskSurface.self, from: JSONSerialization.data(withJSONObject: edit))
            let publication = try patch.commit(surface, agent: agent)
            let updated = model.work.update(key, expecting: publication.installed.revision, advanceRevision: false) {
                $0.values["note"] = "newer"
            }
            try patch.rollback(publication, in: model)
            try verify(updated && model.work.artifact(key)?.title == "Units" && model.work.artifact(key)?.values["note"] == "newer",
                "Compensating a failed verification does not replay an old snapshot over a newer value")
        }

        let request = "Make the amount larger and label the controls in Chinese"
        let before = model.work.artifact(key)?.values
        let replies = model.messages.filter { !$0.isUser }.count
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        model.settings.useFast = false
        func revision(_ instruction: String) -> [String:Any] {
            ["tool_calls":[RequestStep(tool:"manage_task",arguments:JSONText.encode(["operation":"revise_view","instruction":instruction,"complete":true])).call]]
        }
        var calls = 0
        model.agent.completionOverride = { _ in
            calls += 1
            if calls == 1 { return revision(request) }
            let layout: [String: Any] = [
                "html": "<label>请输入需要转换的数量<input data-field='quantity'></label><button data-action='apply'>计算转换后的总金额</button><strong data-bind='amount'></strong>",
                "css": "strong{font-size:28px}", "height": 160, "reusePurpose": "Units",
                "requestedChoiceFields": [], "needsExecution": false
            ]
            return ["tool_calls": [RequestStep(tool: "revise_interface", arguments: JSONText.encode(layout)).call]]
        }
        guard let beforeLayout = model.work.artifact(key)?.revision else { throw PipelineFailure.targetUnavailable }
        var submission = GoalSubmission(request: request, history: [])
        submission.deliveries = [.init(result:request,evidence:.project,target:"t0",binding:.init(artifact:key,revision:beforeLayout))]
        let message = model.appendMessage(request, isUser: true, taskID: id)
        model.submitTaskRequest(request, taskID: id, messageID: message, goal: submission)
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty || model.commandRuns.contains { $0.choice != nil } }
        model.agent.completionOverride = nil
        let saved = WorkRepository(defaults: defaults)
        let goal = saved.snapshot.goals[submission.id]
        let answers = model.messages.filter { !$0.isUser }.dropFirst(replies)
        try verify(calls == 2 && answers.count == 1 && answers.first?.receipt?.goal == submission.id &&
            goal?.status == .completed && goal?.results == [key] && saved.artifact(key)?.revision == beforeLayout + 1,
            "A model-selected layout revision completes once with a reply linked to the original result: " + (answers.first?.text ?? "no reply"))
        try verify(saved.view(id)?.selected == key && saved.view(id)?.markup?.css.contains("28px") == true &&
            saved.view(id)?.markup?.compactHTML == initial.markup.compactHTML &&
            saved.view(id)?.markup?.html.contains("计算转换后的总金额") == true &&
            saved.artifact(key)?.values == before && saved.artifact(key)?.definition.actions.first?.code == old,
            "Reopening the edited view keeps the original data and working action")

        model.settings.main.vision = true
        guard let beforeRedesign = saved.artifact(key)?.revision else { throw PipelineFailure.targetUnavailable }
        var redesign = GoalSubmission(request: "Redesign the form", history: [])
        redesign.deliveries = [.init(result:redesign.request,evidence:.project,target:"t0",binding:.init(artifact:key,revision:beforeRedesign))]
        var compared = false
        var requested = false
        let original = saved.view(id)?.markup
        model.agent.completionOverride = { turns in
            if !requested { requested = true; return revision(redesign.request) }
            let parts = turns.last?["content"] as? [[String: Any]]
            let images = parts?.compactMap { ($0["image_url"] as? [String: String])?["url"] } ?? []
            if !images.isEmpty {
                guard images.count == 2, images.first != images.last, !compared,
                    WorkRepository(defaults: defaults).view(id)?.markup == original else {
                    throw AppError.message("Draft published before comparing both renders")
                }
                compared = true
            }
            let layout: [String: Any] = [
                "html": "<strong data-bind='amount'></strong><input data-field='quantity'><button data-action='apply'>Apply</button>",
                "compactHTML": "<span>Units</span><span data-bind='amount'></span>",
                "css": compared ? "strong{display:block;font-size:32px}" : "strong{font-size:16px}",
                "needsExecution": false, "comparePreview": !compared
            ]
            return ["content": JSONText.encode(layout)]
        }
        let editMessage = model.appendMessage(redesign.request, isUser: true, taskID: id)
        model.submitTaskRequest(redesign.request, taskID: id, messageID: editMessage, goal: redesign)
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty || model.commandRuns.contains { $0.choice != nil } }
        model.agent.completionOverride = nil
        let inspected = WorkRepository(defaults: defaults)
        try verify(compared && inspected.snapshot.goals[redesign.id]?.status == .completed &&
            inspected.view(id)?.markup?.css.contains("32px") == true && inspected.artifact(key)?.values == before,
            "The model compares both renders before the reviewed replacement lands on the same data")

        let clock = UUID()
        let markup = CardMarkup(html: "<strong data-bind='value'></strong>", compactHTML: "<span data-bind='value'></span>", css: "")
        let surface = TaskSurface(title: "Elapsed", markup: markup, fields: [], actions: [], state: [:],
            runtime: TaskRuntimeSpec(sources: [TaskDataSource(key: "value", kind: .elapsed, format: .seconds)]))
        try model.commitTaskSurface(surface, id: clock, ticket: nil)
        guard let resource = model.work.view(clock)?.selected else { throw PipelineFailure.execution }
        model.taskRuntime.control(resource, operation: "pause")
        let edit = RequestRun(model: model, submission: GoalSubmission(request: "Rename", history: []))
        edit.context = TaskRequestContext(input: "Rename", receivedAt: .now, startPolicy: .interfaceFirst,
            submittedTaskID: clock, owner: .workspace(clock))
        try await RequestRun.$current.withValue(edit) {
            let agent = edit.agent
            agent.activeTaskID = clock
            agent.nativeRequestActive = true
            agent.currentRequest = "Rename"
            agent.interfaceTicket = model.beginTaskRevision(clock, .interface)
            defer { if let ticket = agent.interfaceTicket { model.taskRevisions.finish(ticket) } }
            _ = try await agent.execute("present_ui", ["title": "Session", "patch": true, "complete": false])
            _ = try await agent.execute("finish", ["outcome": "task_ready"])
            try verify(model.runtimeTask(resource)?.state.phase == .paused && model.work.view(clock)?.title == "Session",
                       "A paused task can change its layout without being restarted or asked for live samples")
        }
    }
}
#endif
