#if DEBUG
import Foundation

@MainActor
enum CardPrivacyCheck {
    static func run() async throws -> [String] {
        var results = [String]()
        func verify(_ condition: Bool, _ label: String) throws {
            guard condition else { throw AppError.message(label) }
            results.append(label)
        }
        let suite = FreshExperiment.newSuite()
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        defer {
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
        }
        let id = UUID()
        let secret = "private user paragraph"
        let later = "private later text"
        let workflow = ProjectProgram(source: .field, steps: [.init(op: .transform, code: "return {state:{text:input.text}}")],
            button: "Apply", label: "Draft", sample: "sample", expected: "sample")
        let form = TaskForm(inputs: [.init(key: "input", label: "Draft", kind: "textarea")],
            outputs: [.init(key: "result", label: "Result")], buttons: [.init(action: "process", label: "Apply")],
            compactSubject: "Draft", compactKey: "result")
        let initial = TaskSurface(title: "Draft", markup: try form.markup(), fields: ["input"],
            actions: [.init(workflow: workflow, id: "process", kind: .workflow)], state: ["input": secret, "result": "Ready"])
        try model.commitTaskSurface(initial, id: id, ticket: nil)
        guard let key = model.work.view(id)?.selected else { throw PipelineFailure.execution }
        let run = RequestRun(model: model, submission: GoalSubmission(request: "Revise the editor", history: []))
        run.context = TaskRequestContext(input: "Revise the editor", receivedAt: .now, startPolicy: .interfaceFirst,
            submittedTaskID: id, owner: .workspace(id))
        try RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.activeTaskID = id
            agent.nativeRequestActive = true
            agent.interfaceTicket = model.beginTaskRevision(id, .interface)
            defer { if let ticket = agent.interfaceTicket { model.taskRevisions.finish(ticket) } }

            @MainActor func prepare(_ changes: [String:Any]) throws -> (LocalCardPatch, TaskSurface) {
                var draft = changes
                draft["title"] = "Draft"
                draft["patch"] = true
                try CardProgram.expand(&draft, previous: model.work.design(key)?.markup?.program)
                guard let patch = try LocalCardPatch(&draft, agent: agent) else { throw PipelineFailure.execution }
                try ProjectProgram.expand(&draft, model: model, replacing: patch.original.definition.actions.compactMap(\.workflow).first)
                let serialized = try JSONSerialization.data(withJSONObject: draft)
                let text = String(decoding: serialized, as: UTF8.self)
                guard !text.contains(secret), !text.contains(later) else { throw AppError.message("Private values entered verification") }
                let candidate = try JSONDecoder().decode(TaskSurface.self, from: serialized).validated()
                return (patch,candidate)
            }
            @discardableResult
            @MainActor func edit(_ changes: [String:Any]) throws -> (LocalCardPatch, LocalCardPatch.Publication) {
                let (patch,candidate) = try prepare(changes)
                return (patch,try patch.commit(candidate, agent: agent))
            }
            let button = "<button id='mark'>Mark</button>"
            let app: [String:Any] = [
                "html": button, "script": "document.querySelector('#mark').onclick=()=>save({mark:'Y'})",
                "valueKey": "mark", "testState": ["mark": "N"],
                "checks": [["selector": "#mark", "expect": ["mark": "Y"]] as [String:Any]]
            ]
            let (upgrade,publication) = try edit(["app": app, "state": ["mark": "N"]])
            try verify(model.work.artifact(key)?.values["input"] == nil && model.work.artifact(key)?.definition.actions.isEmpty == true,
                "A standalone app does not inherit an unbound workflow's private input")
            try model.work.saveAppChanges(["mark":later],surface:model.surfaceForView(publication.target),
                                          view:publication.target,item:publication.installed)
            model.projectWorkResult(key)
            let rejected = (try? upgrade.rollback(publication,in:model)) == nil
            let concurrent = WorkRepository(defaults:defaults)
            try verify(rejected && concurrent.artifact(key)?.values["mark"] == later &&
                       concurrent.artifact(key)?.protectedInputs?["input"] == secret &&
                       concurrent.design(key)?.previousLocalVersion?.viewID == id,
                       "An automatic rollback cannot discard input saved under different privacy rules")
            let beforeSave = DeliveryGoal.Binding(artifact:key,revision:publication.installed.revision)
            try verify((try? agent.verifyDestination(beforeSave,tool:.presentUi,arguments:["restorePrevious":true],
                                                    in:agent.executionLedger)) == nil,
                       "Restoring a private snapshot still needs an exact version")
            try edit(["restorePrevious": true])
            try verify(model.work.artifact(key)?.values == initial.state, "Undo restores the original workflow and its private input")
            try edit(["restorePrevious": true])
            do {
                let (proposal,candidate) = try prepare(["appEdit":["css":"button{font-weight:600}"]])
                let group = ProjectEdit(id, in: model.work)
                let scope = ToolExecutionContext()
                scope.edit = group
                guard let view = model.work.view(id), let item = model.work.artifact(key) else { throw PipelineFailure.execution }
                let pending = DeliveryGoal(result:"Style this card", evidence:.project, target:id.uuidString,
                                           binding:.init(artifact:key,revision:item.revision))
                try model.work.saveAppChanges(["mark":"during check"],surface:model.surfaceForView(view),view:view,item:item)
                model.projectWorkResult(key)
                try verify(ProjectEdit.canStart(pending,view:id,verifying:false,in:model.work) &&
                           !ProjectEdit.canStart(pending,view:id,verifying:true,in:model.work),
                           "A pending batch member can be edited after typing but cannot reuse a stale observation")
                model.selectedTaskID = id
                model.collapsed = false
                model.measureAttachedProject(id,height:152,viewport:false)
                model.measureAttachedProject(id,height:569,viewport:false)
                guard let staleFit = model.pendingAttachedFit else { throw PipelineFailure.presentation }
                let changed = try ToolExecutionScope.$current.withValue(scope) { try proposal.commit(candidate, agent: agent) }
                try verify(!ProjectEdit.canStart(pending,view:id,verifying:false,in:model.work),
                           "A program change blocks a queued edit bound to an older version")
                try verify(staleFit.isCancelled && model.measuredProjects[id] == 152,
                           "An edit discards an old pending resize but keeps the last fitted height")
                model.collapsed = true
                try verify((try? group.outcome(in:model.work)) == .saved && changed.installed.values["mark"] == "during check",
                           "A grouped program edit keeps private input saved during validation")
                let (undo,prior) = try prepare(["restorePrevious":true])
                let selection = DeliveryGoal.Binding(artifact:key,revision:changed.installed.revision)
                try model.work.saveAppChanges(["mark":"newer"],surface:model.surfaceForView(changed.target),
                                              view:changed.target,item:changed.installed)
                model.projectWorkResult(key)
                try verify((try? group.outcome(in:model.work)) == .saved,
                           "Typing during group review leaves a program-only receipt valid")
                try agent.verifyDestination(selection,tool:.presentUi,arguments:["restorePrevious":true],in:agent.executionLedger)
                _ = try undo.commit(prior,agent:agent)
                try verify((try? group.outcome(in:model.work)) == nil,
                           "An intervening program change invalidates the grouped receipt")
                let saved = WorkRepository(defaults:defaults)
                try verify(saved.artifact(key)?.values["mark"] == "newer" &&
                           saved.design(key)?.markup?.program?.css == nil && saved.view(id)?.selected == key,
                           "Undo of a local program keeps text entered during verification on the same project")
                try verify((try? agent.verifyDestination(selection,tool:.presentUi,arguments:["restorePrevious":true],
                                                        in:agent.executionLedger)) == nil,
                           "A completed undo breaks the previous program's version lock")
            }
            guard let item = model.work.artifact(key), item.definition.privateState == true,
                  model.work.update(key, expecting: item.revision, { $0.values["mark"] = later }) else { throw PipelineFailure.execution }
            model.projectWorkResult(key)
            try edit(["appEdit": ["height": 208]])
            try edit(["app": app, "state": ["mark": "N"]])
            try edit(["restorePrevious": true])
            let reopened = WorkRepository(defaults: defaults)
            guard let saved = reopened.artifact(key), let task = model.sideTasks.first(where: { $0.id == id }) else {
                throw PipelineFailure.execution
            }
            try verify(saved.values["mark"] == later && saved.protectedInputs?["input"] == secret,
                "App defaults, later edits, undo and reopening preserve both sets of user data")
            var alternative = task
            alternative.taskSurface?.markup.program = nil
            var goal = DeliveryGoal(result:"Change the program", evidence:.project, target:"t0")
            goal.binding = .init(artifact:key, revision:saved.revision)
            @MainActor func pending(_ goal: DeliveryGoal) throws -> Bool {
                let ledger = RequestExecutionLedger()
                try ledger.declare([goal])
                return ledger.needsProgramEdit(saved)
            }
            let editing = try pending(goal)
            goal.operation = "invoke"
            let invoking = try pending(goal)
            goal.operation = nil
            goal.binding = .init(artifact:key, revision:saved.revision - 1)
            let stale = try pending(goal)
            goal.binding = .init(artifact:UUID(), revision:saved.revision)
            let other = try pending(goal)
            try verify(editing && !invoking && !stale && !other, "Only a pending edit of this exact revision requests source")
            let mounted = AgentContext.task(task, liveObjects:true, editing:editing)
            let program = mounted["app"] as? [String:Any]
            try verify(program?["html"] as? String == button && program?["testState"] == nil &&
                       program?["resources"] == nil && AgentContext.task(task, liveObjects:true)["app"] == nil,
                       "Only a bound mounted edit sees program text without test values or resources")
            var large = task
            large.taskSurface?.markup.program?.html = String(repeating:"x",count:9000)
            try verify(AgentContext.task(large,liveObjects:true,editing:true)["app"] == nil,
                       "Large mounted programs remain available via explicit inspection")
            var restricted = task
            restricted.taskSurface?.markup.program?.script = "const apiKey='fixture'"
            try verify(AgentContext.task(restricted,liveObjects:true,editing:true)["app"] == nil &&
                       !ProgramWorkspace.CardDraft.canInline(["html":"<img src='data:image/png;base64,AA=='>"]) &&
                       !ProgramWorkspace.CardDraft.canInline(["script":"let source='https://example.invalid'"]),
                       "Small programs containing sensitive or embedded content are not inlined")
            let packets = [mounted, AgentContext.task(task), AgentContext.task(task, definition: true),
                           AgentContext.task(alternative, definition: true), agent.inspectResults([:])]
            try verify(saved.exposedValues.isEmpty && packets.allSatisfy {
                let text = JSONText.encode($0)
                return !text.contains(secret) && !text.contains(later)
            }, "Task inspection, result inspection and composition cannot read private app values")
            var bound = app
            bound["html"] = "<textarea data-field='input'></textarea><button data-action='process'>Apply</button>" + button
            let plan = try JSONSerialization.jsonObject(with: JSONEncoder().encode(workflow))
            try edit(["app": bound, "workflow": plan])
            try edit(["appEdit": ["height": 212]])
            let combined = model.work.artifact(key)
            try verify(combined?.definition.actions.first?.workflow == workflow && combined?.definition.fields == ["input"]
                && combined?.values["input"] == secret && combined?.values["mark"] == later,
                "Binding the workflow again restores its input and retains operations through app edits")
            let ai = ProjectProgram(source: .field, steps: [.init(op: .generate, instruction: "Summarize the draft.")],
                button: "Summarize", label: "Draft")
            try edit(["app": bound, "workflow": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ai))])
            let authored = model.work.design(key)?.markup?.program?.html
            try edit(["appEdit": ["height": 220]])
            try verify(authored == (bound["html"] as? String) && model.work.design(key)?.markup?.program?.html == authored
                && model.work.artifact(key)?.definition.actions.first?.workflow == ai,
                "An AI workflow retains the authored control and the same native disclosure scope across edits")
        }
        return results
    }
}
#endif
