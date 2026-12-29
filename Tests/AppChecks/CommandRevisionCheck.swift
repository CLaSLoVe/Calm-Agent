#if DEBUG
import Foundation

@MainActor
enum CommandRevisionCheck {
    static func run(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment()
        defer { trial.finish() }
        let model = trial.model
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let first = UUID(), second = UUID()
        let app = CardProgram(html:"<main><output></output><button>Capture</button></main>",
            script:"/* PrivateProgram */document.querySelector('button').onclick=()=>save({sample:'7'})",
            valueKey:"sample", checks:[.init(selector:"button",expect:["sample":"7"])],
            testState:["sample":"3","field":"PrivateFixture"])
        for id in [first,second] {
            let surface = TaskSurface(title:"Sensor",markup:try app.markup(),fields:[],actions:[],
                                      state:["sample":"5","field":"PrivateValue"])
            try model.commitTaskSurface(surface,id:id,ticket:nil)
        }
        let snapshot = CommandSnapshot(model,owner:first,forced:false)
        model.selectedTaskID = first
        let global = CommandSnapshot(model,owner:nil,forced:false)
        model.selectedTaskID = second
        let switched = CommandSnapshot(model,owner:nil,forced:false)
        try verify(global.targets.mapValues(\.id) == switched.targets.mapValues(\.id) &&
                   global.uiReferences["selected"].flatMap { global.targets[$0]?.id } == first &&
                   switched.uiReferences["selected"].flatMap { switched.targets[$0]?.id } == second,
                   "Highlighting a different project changes its reference without reordering identical candidates")
        guard let a = snapshot.targets.first(where: { $0.value.id == first })?.key,
              let b = snapshot.targets.first(where: { $0.value.id == second })?.key,
              let key = global.targets.first(where: { $0.value.id == second })?.key,
              let original = model.work.view(second).flatMap({ model.work.artifact($0.selected) })
        else { throw PipelineFailure.execution }
        let request = GoalSubmission(request:"Apply the agreed revision",history:[])
        var calls = 0
        func resolve(_ input:[String:Any], tool:String = "resolve_command") async throws -> CommandDecision {
            model.commandToolCheck = { messages, tools in
                calls += 1
                let body = JSONText.encode(messages) + JSONText.encode(tools)
                guard !["PrivateValue","PrivateProgram","PrivateFixture"].contains(where:body.contains)
                else { throw PipelineFailure.execution }
                return ["tool_calls":[RequestStep(tool:tool,arguments:JSONText.encode(input)).call]]
            }
            return try await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
                try await request.firstStep(in:model,snapshot:tool == "resolve_command" ? snapshot : global)
            }
        }
        let delivery = ["evidence":"project","result":"Display change","target":b]
        let change = ["find":"Capture","replace":"Read"]
        var edit: [String:Any] = ["action":"task","deliveries":[delivery],
                                 "revision":["text":[change],"complete":true] as [String:Any]]
        let selected = try await resolve(edit)
        try verify(calls == 1 && selected.target == b && selected.initialCall != nil &&
                   selected.submission?.deliveries?.first?.binding?.artifact == original.id,
                   "A complete edit follows the model's exact target across identical cards, without sending source or values")
        for fragment: [String:Any] in [
            ["text":[change]], ["text":[change],"complete":false],
            ["title":"Partial","text":[["find":"Unknown","replace":"New"]],"complete":true],
            ["text":[change],"complete":true,"script":"unexpected"]
        ] {
            var partial = edit
            partial["revision"] = fragment
            let decision = try await resolve(partial)
            try verify(decision.initialCall == nil && decision.target == b,
                       "An incomplete, unsupported or unverifiable revision keeps the same destination for planning")
        }
        var combined = edit
        var behavior: [String:Any] = delivery
        behavior["interactions"] = ["update"]
        combined["deliveries"] = [behavior]
        let compound = try await resolve(combined)
        try verify(compound.initialCall == nil && compound.target == b,"A text edit cannot discharge a required behavior")
        edit["target"] = a
        let conflict = try? await resolve(edit)
        try verify(conflict == nil && model.work.artifact(original.id)?.revision == original.revision,
                   "Contradictory destinations cannot write to either project")

        let existing = ["deliveries":[["evidence":"project","result":"Modify","target":key]]]
        let read = try await resolve(existing,tool:"inspect_results")
        let write = try await resolve(existing,tool:"present_ui")
        let create = try await resolve(["deliveries":[["evidence":"project","result":"Create","target":"new"]],
                                        "title":"Other"],tool:"present_ui")
        try verify(read.target == key && read.initialCall != nil && write.target == key && write.initialCall == nil &&
                   create.target == nil && create.initialCall != nil,
                   "Preparatory reads and uninspected writes retain the edit target, independent creations stay independent")
        var unsafe = app
        unsafe.html = "<main><button>Capture</button><button>Capture</button></main>"
        let duplicate = try await CardAppProbe.textEdits([change],in:unsafe,state:original.values)
        unsafe.html = app.html
        unsafe.script = "const b=document.querySelector('button');document.querySelector('output').textContent=b.textContent;b.textContent='Go'"
        let moved = try await CardAppProbe.textEdits([change],in:unsafe,state:original.values)
        unsafe.script = "if(state.sample==='5')document.querySelector('button').textContent='Waiting'"
        let live = try await CardAppProbe.textEdits([change],in:unsafe,state:original.values)
        unsafe.script = app.script
        unsafe.compactHTML = "<strong>Capture</strong>"
        let repeated = try await CardAppProbe.textEdits([change],in:unsafe,state:original.values)
        try verify([duplicate,moved,live,repeated].allSatisfy { $0 == nil },
                   "The same change must be unambiguous in the current state, without a second rendering to update")
    }
}
#endif
