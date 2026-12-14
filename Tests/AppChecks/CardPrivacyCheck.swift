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

            @MainActor func edit(_ changes: [String:Any]) throws {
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
                _ = try patch.commit(candidate, agent: agent)
            }
            let button = "<button id='mark'>Mark</button>"
            let app: [String:Any] = [
                "html": button, "script": "document.querySelector('#mark').onclick=()=>save({mark:'Y'})",
                "valueKey": "mark", "testState": ["mark": "N"],
                "checks": [["selector": "#mark", "expect": ["mark": "Y"]] as [String:Any]]
            ]
            try edit(["app": app, "state": ["mark": "N"]])
            try verify(model.work.artifact(key)?.values["input"] == nil && model.work.artifact(key)?.definition.actions.isEmpty == true,
                "A standalone app does not inherit an unbound workflow's private input")
            try edit(["restorePrevious": true])
            try verify(model.work.artifact(key)?.values == initial.state, "Undo restores the original workflow and its private input")
            try edit(["restorePrevious": true])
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
            let packets = [AgentContext.task(task), AgentContext.task(task, definition: true),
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
