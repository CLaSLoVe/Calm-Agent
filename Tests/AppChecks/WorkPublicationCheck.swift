#if DEBUG
import Foundation

private final class RejectingProjectDefaults: UserDefaults {
    var rejectWrites = false
    override func set(_ value: Any?, forKey key: String) {
        if rejectWrites && key == "work.v1" { return }
        super.set(value, forKey: key)
    }
}

@MainActor
enum WorkPublicationCheck {
    static func run() async throws -> [String] {
        var checks = [String]()
        let suite = "orvlet.publication." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let repo = WorkRepository(defaults: defaults)
        let goal = UUID(), run = UUID(), first = UUID(), second = UUID()
        repo.begin(goalID: goal, runID: run, request: "Synthetic publication")
        let publishing = try repo.reserveEffect(runID: run, operation: "publish", newViews: [first, second], wholeGoal: true)
        let external = try repo.reserveEffect(runID: run, operation: "external")
        let retained = try repo.retain(title: "Earlier", values: ["a": "1"], definition: WorkDefinition(),
                                   design: WorkDesign(), goalID: goal)
        let a = try repo.retain(title: "First", values: ["a": "2"], definition: WorkDefinition(), design: WorkDesign(), goalID: nil)
        let b = try repo.retain(title: "Second", values: ["b": "3"], definition: WorkDefinition(), design: WorkDesign(), goalID: nil)
        let staged = repo.update(b, expecting: 1, persist: false, advanceRevision: false) {
            $0.checked = Date(timeIntervalSinceReferenceDate: .nan)
        }
        do {
            try repo.bindNewViews([UUID()], runID: run, token: external)
            throw PipelineFailure.execution
        } catch is EncodingError {}
        let recovered = repo.update(b, expecting: 1, advanceRevision: false) { $0.checked = .now }
        try StateMachineCheck.require(staged && recovered && repo.snapshot.attempts[run]?.effects?[external]?.newViews == nil &&
            WorkRepository(defaults: defaults).snapshot.attempts[run]?.effects?[external]?.newViews == nil,
            "A failed reservation change cannot attach later work to an unconfirmed destination", &checks)
        let one = WorkView(id: first, artifacts: [a], selected: a, layout: .single, title: "First")
        let two = WorkView(id: second, artifacts: [b], selected: b, layout: .single, title: "Second")
        var invalid = two
        invalid.selected = UUID()
        do { try repo.putViews([one, invalid]); throw PipelineFailure.execution }
        catch is AppError {}
        try StateMachineCheck.require(repo.view(first) == nil && WorkRepository(defaults: defaults).view(first) == nil,
            "A rejected destination leaves no prefix of the requested views on disk or in memory", &checks)
        try repo.putViews([one, two])
        try repo.confirmDelivery(of: [one, two])
        var alternate = one
        alternate.title = "Never published"
        do { try repo.confirmDelivery(of: [alternate]); throw PipelineFailure.execution }
        catch is EffectUnconfirmed {}
        let alias = WorkView(id: UUID(), artifacts: [a], selected: a, layout: .single, title: "Other view")
        try repo.putView(alias)
        let surface = TaskSurface(title: "Next", markup: CardMarkup(html: "", css: ""), fields: [], actions: [], state: ["a": "4"])
        do {
            _ = try repo.publishSurface(surface, goalID: goal, replacing: a, file: nil) { _ in
                var invalid = one
                invalid.height = .nan
                return [invalid]
            }
            throw PipelineFailure.execution
        } catch is EncodingError {}
        let prior = WorkRepository(defaults: defaults)
        try StateMachineCheck.require(repo.artifact(a)?.revision == 1 && prior.artifact(a)?.values["a"] == "2"
            && prior.view(first)?.height == nil && prior.view(alias.id)?.selected == a,
            "An encoding failure keeps the previous revision available to both views after reopening", &checks)
        let (updated, _) = try repo.publishSurface(surface, goalID: nil, replacing: a, file: nil) { _ in [one] }
        let restored = WorkRepository(defaults: defaults, recoverInterrupted: true)
        try StateMachineCheck.require(updated == a && restored.artifact(a)?.revision == 2 && restored.view(alias.id)?.selected == a
            && restored.artifact(a)?.values["a"] == "4" && restored.snapshot.goals[goal]?.results == [retained, a, b],
            "A committed revision preserves shared identity and every delivered result across restart", &checks)
        try StateMachineCheck.require(restored.snapshot.attempts[run]?.effects?[publishing]?.state == .verified
            && restored.snapshot.attempts[run]?.effects?[external]?.state == .unconfirmed
            && restored.snapshot.goals[goal]?.status == .waiting,
            "A local delivery cannot absorb an outstanding external operation", &checks)
        restored.settleEffect(runID: run, token: external, state: .verified)
        restored.settleEffect(runID: run, token: external, state: .unconfirmed)
        let again = WorkRepository(defaults: defaults, recoverInterrupted: true)
        try StateMachineCheck.require(again.snapshot.goals[goal]?.status == .completed
            && again.snapshot.attempts[run]?.effects?[external]?.state == .verified
            && again.snapshot.goals[goal]?.results == [retained, a, b],
            "A late receipt resolves its original operation once without duplicating local results", &checks)

        let revision = again.artifact(a)!.revision
        let invalidUpdate = again.update(a, expecting: revision) { record in
            record.values["a"] = "5"
            record.checked = Date(timeIntervalSinceReferenceDate: .nan)
        }
        let afterFailure = WorkRepository(defaults: defaults)
        try StateMachineCheck.require(!invalidUpdate && again.artifact(a)?.revision == revision &&
            again.artifact(a)?.values["a"] == "4" && afterFailure.artifact(a)?.values["a"] == "4",
            "A failed ordinary save rejects the change and rolls back the in-memory revision", &checks)
        do {
            _ = try again.retain(title: "Broken replacement", values: ["a":"6"], definition: WorkDefinition(),
                                 design: WorkDesign(markup: CardMarkup(html: "", css: "", height: .nan)),
                                 goalID: nil, replacing: a)
            throw PipelineFailure.execution
        } catch is EncodingError {}
        let validUpdate = again.update(b, expecting: again.artifact(b)!.revision) { $0.values["b"] = "independent" }
        let afterSecond = WorkRepository(defaults: defaults)
        try StateMachineCheck.require(validUpdate && again.artifact(a)?.revision == revision &&
            afterSecond.artifact(a)?.values["a"] == "4" && afterSecond.artifact(b)?.values["b"] == "independent",
            "An invalid replacement cannot poison subsequent saves to another project", &checks)
        try await queuedOperationChecks(&checks)
        try await revisionChecks(&checks)

        let file = WorkFile(directoryID: UUID(), name: "trial.txt", preview: "first")
        let initial = Data("first".utf8)
        try file.write(initial)
        defer { file.discardUnpublished() }
        do { try file.write(Data("second".utf8)); throw PipelineFailure.execution }
        catch is CocoaError {}
        let bytes = try Data(contentsOf: file.existingURL())
        try StateMachineCheck.require(bytes == initial, "A second publication cannot replace an immutable document generation", &checks)
        return checks
    }

    private static func queuedOperationChecks(_ checks: inout [String]) async throws {
        let suite = FreshExperiment.newSuite()
        let defaults = RejectingProjectDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        defer {
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            model.browser.dispose()
            defaults.removePersistentDomain(forName: suite)
        }
        let action = TaskSurfaceAction(id: "add", kind: .code, code: "return {state:{count:Number(state.count)+1}};")
        let result = try model.work.retain(title: "Print run", values: ["count":"3"],
            definition: WorkDefinition(actions: [action], journal: .init(valueKey: "count", scope: .allTime)),
            design: WorkDesign(), goalID: nil)
        let agent = RequestRun(model: model).agent
        let command = ["result": result.uuidString, "action": "add"]
        defaults.rejectWrites = true
        var rejected = false
        do { _ = try await agent.operateResult(command) } catch { rejected = true }
        defaults.rejectWrites = false
        try StateMachineCheck.require(rejected && model.work.artifact(result)?.values["count"] == "3"
            && WorkRepository(defaults: defaults).artifact(result)?.values["count"] == "3",
            "A queued action denied storage cannot claim the preceding Ready result", &checks)
        let receipt = try await agent.operateResult(command)
        try StateMachineCheck.require(receipt["verified"] as? Bool == true
            && WorkRepository(defaults: defaults).artifact(result)?.values["count"] == "4",
            "A subsequent queued action commits exactly once and confirms its own revision", &checks)
        let source = APIDataSpec(url:"https://example.invalid/reading",
            fields:[.init(key:"reading",label:"Reading",pointer:"/reading")],refreshSeconds:120)
        let sensor = try model.retainWorkResult(title:"Drying rack", values:["reading":"32"], spec:source)
        let runtime = TaskRuntimeSpec(sources:[.init(key:"elapsed",kind:.elapsed,format:.seconds)])
        let clock = try model.work.retain(title:"Proofing time", values:["elapsed":"1"],
            definition:WorkDefinition(actions:[.init(id:"hold",kind:.runtime,operation:"pause"),
                                                .init(id:"unknown",kind:.runtime,operation:"unsupported")],runtime:runtime),
            design:WorkDesign(),goalID:nil)
        for (id, action, status) in [(sensor,"stopUpdates","Stopped"),(clock,"hold","Paused")] {
            let command = ["result": id.uuidString, "action":action]
            let prior = model.work.artifact(id)?.revision
            defaults.rejectWrites = true
            var denied = false
            do { _ = try await agent.operateResult(command) } catch { denied = true }
            defaults.rejectWrites = false
            try StateMachineCheck.require(denied && model.work.artifact(id)?.revision == prior
                && WorkRepository(defaults:defaults).artifact(id)?.status == "Ready",
                "Denied " + action + " leaves the active project untouched and never verifies", &checks)
            let actual = try await agent.operateResult(command)
            try StateMachineCheck.require(actual["verified"] as? Bool == true
                && WorkRepository(defaults:defaults).artifact(id)?.status == status,
                "A confirmed " + action + " survives reopening the project", &checks)
        }
        var unknown = false
        do { _ = try await agent.operateResult(["result":clock.uuidString,"action":"unknown"]) } catch { unknown = true }
        try StateMachineCheck.require(unknown && model.work.artifact(clock)?.runtimeState?.phase == .paused,
            "An unsupported command cannot reuse the receipt for a paused runtime", &checks)
        var view = WorkView(id:UUID(),artifacts:[result],selected:result,layout:.single,title:"Print run")
        var other = WorkView(id:UUID(),artifacts:[sensor],selected:sensor,layout:.single,title:"Drying rack")
        try model.work.putViews([view,other])
        let focus = ProjectEdit(view.id,in:model.work)
        let scope = ToolExecutionContext()
        scope.edit = focus
        try ToolExecutionScope.$current.withValue(scope) {
            other.reminder = CardReminderRule(key:"reading",condition:.changed,message:"Changed")
            try model.work.putView(other)
            let unrelated = try focus.outcome(in:model.work)
            try StateMachineCheck.require(unrelated == .unchanged,"A sibling publication gives the target no edit receipt", &checks)
            view.reminder = CardReminderRule(key:"count",condition:.atLeast,value:"9",message:"Change tray")
            defaults.rejectWrites = true
            var refused = false
            do { try model.work.putView(view) } catch { refused = true }
            defaults.rejectWrites = false
            let failed = try focus.outcome(in:model.work)
            try StateMachineCheck.require(refused && failed == .unchanged, "A rejected reminder produces no publication evidence", &checks)
            try model.work.putView(view)
            let saved = try focus.outcome(in:model.work)
            try StateMachineCheck.require(saved == .saved && WorkRepository(defaults:defaults).view(view.id)?.reminder == view.reminder,
                "An invisible reminder change is a persisted edit without a layout change", &checks)
        }
        let execution = ProjectEdit(view.id,in:model.work)
        let invocation = ToolExecutionContext()
        invocation.edit = execution
        _ = try await ToolExecutionScope.$current.withValue(invocation) {
            try await model.checkedWorkOperation(result, action:"add", fields:[:], owner:view.id)
        }
        let executed = try execution.outcome(in:model.work)
        let stamp = ProjectEdit.version(view.id,in:model.work.snapshot)
        view.reminder = nil
        try model.work.putView(view)
        try StateMachineCheck.require(executed == .executed && stamp?.revision == model.work.artifact(result)?.revision
            && (try? execution.outcome(in:model.work)) == nil && (try? focus.outcome(in:model.work)) == nil,
            "A concurrent view edit with the same result revision invalidates both execution and publication evidence", &checks)
        let refresh = ProjectEdit(view.id,in:model.work)
        let advanced = model.work.update(result,expecting:model.work.artifact(result)!.revision) { $0.checked = Date() }
        try StateMachineCheck.require(advanced && (try? refresh.outcome(in:model.work)) == nil,
            "An independent refresh cannot certify a scoped edit", &checks)
        let note = String(repeating: "a", count: 3 * 1024 * 1024)
        let large = try model.work.retain(title: "Notebook", values: ["note":note], definition: WorkDefinition(),
                                          design: WorkDesign(), goalID: nil)
        let accepted = model.work.update(large, expecting: 1) { $0.values["draft"] = String(note.prefix(2 * 1024 * 1024)) }
        try StateMachineCheck.require(!accepted && model.work.artifact(large)?.values == ["note":note]
            && WorkRepository(defaults: defaults).artifact(large)?.values == ["note":note],
            "A small patch exceeding total storage leaves the existing project readable", &checks)
    }

    private static func revisionChecks(_ checks: inout [String]) async throws {
        let suite = FreshExperiment.newSuite()
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        let previous = CardInference.completionCheck
        let id = UUID()
        defer {
            CardInference.completionCheck = previous
            if let key = model.work.view(id)?.selected, let output = model.work.artifact(key)?.workflowOutput {
                model.attachmentStore.discard(output)
            }
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            model.browser.dispose()
            defaults.removePersistentDomain(forName: suite)
        }
        var packets = [[String]]()
        CardInference.completionCheck = { messages, _ in
            packets.append(messages.dropFirst().compactMap { $0["content"] as? String })
            return ["content":"Delivered"]
        }
        let plan = ProjectProgram(source:.field, steps:[.init(op:.generate,instruction:"Review this passage.")],
                                button:"Review", label:"Draft", history:true)
        let layout = CardMarkup(html:"<textarea data-field='input'></textarea><button data-action='process'>Review</button>",
                                compactHTML:"<span data-bind='workflowStatus'></span>", css:"")
        var surface = TaskSurface(title:"Passages", markup:layout, fields:["input"],
            actions:[.init(workflow:plan,id:"process",kind:.workflow)],
            state:["input":"","result":"Ready","workflowStatus":"Ready","note":"Keep this note"])
        try model.commitTaskSurface(surface, id:id, ticket:nil)
        guard let key = model.work.view(id)?.selected else { throw PipelineFailure.execution }
        func send(_ input: String) async throws {
            guard let job = model.performWorkAction(viewID:id,action:"process",fields:["input":input])
            else { throw PipelineFailure.execution }
            await job.value
            guard let item = model.work.artifact(key), item.issue == nil else { throw PipelineFailure.execution }
            surface.state = item.values
        }
        try await send("First passage")
        surface.markup.css = "button{padding:6px}"
        try model.commitTaskSurface(surface, id:id, ticket:nil)
        try await send("Second passage")
        try StateMachineCheck.require(packets.last == ["First passage","Delivered","Second passage"],
            "A visual revision preserves both the local exchanges and the active context", &checks)
        surface.actions[0].workflow?.steps[0].instruction = "Summarize the passage."
        surface.state["note"] = nil
        try model.commitTaskSurface(surface, id:id, ticket:nil)
        let revised = WorkRepository(defaults:defaults).artifact(key)
        try StateMachineCheck.require(revised?.displayHistory?.map(\.input) == ["First passage","Second passage"] &&
            revised?.workflowContext.isEmpty == true,
            "Changing the instruction keeps the local transcript without granting access to earlier exchanges", &checks)
        try await send("Third passage")
        try await send("Fourth passage")
        try StateMachineCheck.require(packets.suffix(2).elementsEqual([["Third passage"],["Third passage","Delivered","Fourth passage"]]),
            "Only exchanges from the revised behavior reach the model", &checks)

        let run = RequestRun(model:model, submission:GoalSubmission(request:"Undo the last two changes", history:[]))
        run.context = TaskRequestContext(input:"Undo the last two changes", receivedAt:.now, startPolicy:.interfaceFirst,
                                         submittedTaskID:id, owner:.workspace(id))
        try RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.activeTaskID = id
            agent.nativeRequestActive = true
            agent.interfaceTicket = model.beginTaskRevision(id,.interface)
            defer { if let ticket = agent.interfaceTicket { model.taskRevisions.finish(ticket) } }
            for styled in [true, false] {
                var draft: [String:Any] = ["restorePrevious":true,"title":"Passages"]
                guard let patch = try LocalCardPatch(&draft,agent:agent) else { throw PipelineFailure.presentation }
                let candidate = try JSONDecoder().decode(TaskSurface.self,from:JSONSerialization.data(withJSONObject:draft)).validated()
                _ = try patch.commit(candidate,agent:agent)
                let reopened = WorkRepository(defaults:defaults)
                guard let view = reopened.view(id), let item = reopened.artifact(key),
                      let markup = view.markup ?? reopened.design(key)?.markup else { throw PipelineFailure.execution }
                try StateMachineCheck.require(view.selected == key && markup.css.contains("padding") == styled &&
                    item.definition.actions.first?.workflow == plan && item.values["input"] == "Fourth passage" &&
                    item.values["note"] == "Keep this note" && item.displayHistory?.count == 4 && item.workflowContext.isEmpty,
                    styled ? "First undo restores behavior without resending older context" :
                        "Second undo restores the original style and retains later data across reload", &checks)
            }
        }
    }
}
#endif
