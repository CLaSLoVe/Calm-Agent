import AppKit

@MainActor
enum CommandIntakeCheck {
    // Also runs inside the signed, offline candidate. Never submit a live request
    // or perform the control. Only the model response boundary is simulated.
    static func contract(in model: AppModel) async throws -> Bool {
        try musicContract()
        let previous = model.sideTasks
        defer { model.sideTasks = previous }
        let timer = try SideTask.countdown(seconds:1200, title:"Sample", receivedAt:Date())
        var player = SideTask(kind:.web, title:"Studio")
        player.listening = true
        player.musicSessionRole = .shared
        let track = MusicTrack(id:"abcdefghijk",title:"Sample",isLive:false)
        player.musicQueue = MusicQueue(current:track)
        player.sourceURL = track.url
        model.sideTasks = [player,timer]
        let snapshot = CommandSnapshot(model,owner:nil,forced:false)
        guard let a = snapshot.targets.first(where: { $0.value.id == timer.id })?.key,
              let b = snapshot.targets.first(where: { $0.value.id == player.id })?.key,
              snapshot.controls[a]?.contains("pause") == true,
              snapshot.controls[b]?.contains("resume") == true else { throw AppError.message("The input contract requires a running timer and an idle player with distinct control sets") }
        let schema = CommandDecision.schema(for:[.control,.task], snapshot:snapshot)
        let preview = TriageChoice(type:"choice",choice:"plan",confidence:0.60,
                                   probabilities:["plan":0.60,"unsure":0,a:0.40])
        let budget = DecisionLimit.Budget()
        var calls = 0
        let choice = try await DecisionLimit.$budget.withValue(budget) {
            guard try preview.projectChoice(options:["plan","unsure",a]) == nil, !budget.retried
            else { throw AppError.message("An uncertain preview consumed the planning retry") }
            return try await StructuredResponse.generate(name:"resolve_command", messages:[], schema:schema,
                complete: { _,_,_ in
                    calls += 1
                    var response = ["action":"control","target":b,"operation":"resume"]
                    if calls == 1 { response["query"] = "additional input" }
                    return ["content":JSONText.encode(response)]
                }, validate: { raw in
                    let step = try JSONDecoder().decode(CommandDecision.self, from:Data(raw.utf8))
                    try step.validate()
                    try snapshot.validateControl(step,raw:raw)
                    return step
                })
        }
        guard budget.retried, calls == 2, choice.target == b, choice.operation == "resume",
              model.sideTasks.first?.musicQueue == player.musicQueue,
              model.sideTasks.last?.deadline == timer.deadline else { throw AppError.message("The corrected operation must leave both targets unchanged before dispatch") }
        return true
    }

    private static func musicContract() throws {
        let music = AgentToolName.findMusic.rawValue
        let required: [String:Any] = ["query":"Instrumental","selection":"song","placement":"replace","recording":"abcdefghijk"]
        try ToolContract.validate(music, required)
        guard let schema = AgentToolRegistry.parameters[music],
              let fields = schema["properties"] as? [String:Any], fields["recording"] != nil else {
            throw PipelineFailure.interpretation
        }
        var unsupported = required
        unsupported["provider"] = "unsupported"
        guard (try? ToolContract.validate(music, unsupported)) == nil else { throw PipelineFailure.interpretation }
        #if FERRILA_JAMENDO
        guard fields["provider"] != nil, fields["tags"] != nil else { throw PipelineFailure.interpretation }
        for provider in ["automatic", "jamendo", "youtube"] {
            try ToolContract.validate(music, required.merging(["provider":provider]) { _, value in value })
        }
        #else
        guard fields["provider"] == nil, fields["tags"] == nil else { throw PipelineFailure.interpretation }
        #endif
        let current = MusicTrack(id:"abcdefghijk",title:"Studio")
        let next = MusicTrack(id:"bcdefghijkl",title:"Studio")
        var player = SideTask(kind:.web,title:current.title)
        player.musicSessionRole = .shared
        player.musicQueue = MusicQueue(current:current, upcoming:[next])
        player.sourceURL = current.url
        let request = MusicRequest(query:next.title, selection:.song, placement:.replace, recording:next.id)
        guard try request.referencedTrack(in:MusicRequest.Choices(player)) == next,
              (try? request.referencedTrack(in:nil)) == nil else { throw PipelineFailure.targetUnavailable }
    }

    #if DEBUG
    private enum Preview { case off, plan, uncertain, unsure, timeout, repeatedInvalid }

    // Submit to the real editor delegate with no window, keyboard events or external service.
    private static func enter(_ text: String, in model: AppModel) async throws {
        model.commandPanelVisible = true
        model.chatVisible = true
        model.command = text
        model.selectedCommandSuggestion = nil
        let field = CommandTextField(model:model), editor = NSTextView(frame:.zero)
        editor.string = text
        guard field.window == nil, editor.window == nil,
              field.control(field, textView:editor, doCommandBy:#selector(NSResponder.insertNewline(_:)))
        else { throw PipelineFailure.presentation }
        await model.dialogueJob?.value
    }

    static func run() async throws -> [String] {
        var results = [String]()
        func check(_ value: Bool, _ label: String) throws {
            guard value else { throw AppError.message(label) }
            results.append(label)
        }
        for mode in [Preview.uncertain, .off, .plan, .unsure, .timeout, .repeatedInvalid] {
            let trial = FreshExperiment(), model = trial.model
            defer { trial.finish() }
            model.onCommandPanel = { _,_ in }
            model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
            model.settings.useFast = mode != .off
            let first = try model.startTimer(seconds:1800, title:"Kiln")
            let other = try model.startTimer(seconds:2100, title:"Dryer")
            var snapshot = CommandSnapshot(model,owner:nil,forced:false)
            snapshot.includeSavedProjects(model)
            guard let handle = snapshot.targets.first(where:{ $0.value.id == first })?.key else {
                throw AppError.message("Timer fixture is missing from the command snapshot")
            }
            var quick = 0, full = 0
            model.projectDecisionCheck = { _, options in
                quick += 1
                if mode == .timeout { throw URLError(.timedOut) }
                let selected = mode == .unsure ? "unsure" : "plan"
                let confidence = mode == .uncertain || mode == .repeatedInvalid ? 0.6 : 1
                var scores = options.mapValues { _ in 0.0 }
                scores[selected] = confidence
                scores[handle] = 1 - confidence
                return TriageChoice(type:"choice",choice:selected,confidence:confidence,probabilities:scores)
            }
            model.commandToolCheck = { _,_ in
                full += 1
                let value: [String:Any]
                if mode == .unsure {
                    value = ["action":"ask","message":"Which one?",
                             "options":[["title":"Kiln","detail":"Use the kiln timer"]]]
                } else {
                    value = ["action":"control","target":handle,"operation":full == 1 || mode == .repeatedInvalid ? "invalid" : "pause"]
                }
                return ["tool_calls":[RequestStep(tool:"resolve_command", arguments:JSONText.encode(value)).call]]
            }
            let text = mode == .unsure ? "Open the earlier one" : "Pause the kiln timer"
            try await enter(text, in:model)
            let paused = model.sideTasks.first(where: { $0.id == first })?.pausedSeconds != nil
            try check(quick == (mode == .off ? 0 : 1) && model.sideTasks.count == 2 &&
                      model.sideTasks.first(where:{ $0.id == other })?.deadline != nil,
                      "Preview \(mode) leaves the unrelated timer untouched")
            switch mode {
            case .unsure:
                guard case .exchange = model.dialogue else { throw PipelineFailure.interpretation }
                try check(full == 0 && !paused,"Explicit ambiguity asks immediately without any action or second model")
            case .timeout:
                try check(full == 1 && !paused && model.retryHint == text,
                          "A failed inference and a malformed replacement cannot trigger a third attempt")
            case .repeatedInvalid:
                try check(full == 2 && !paused && model.retryHint == text,
                          "Two invalid decisions preserve the typed request without a write")
                model.acceptRetryHint()
                try check(model.command == text, "Restoring a failed request does not resubmit it")
            default:
                try check(full == 2 && paused && model.retryHint == nil,
                          "After \(mode) the model can correct an invalid control once before committing")
            }
        }
        let trial = FreshExperiment()
        defer { trial.finish() }
        try check(try await contract(in:trial.model), "A parameterless control cannot silently discard additional input")
        try await checkDirectActions(check)
        try MusicCheck.checkMusic(check)
        if CommandLine.arguments.contains("--command-intake-only") {
            try await MusicCheck.dynamicPlayer(check)
            for fileFirst in [false,true] {
                try await cardAndFile(fileFirst:fileFirst, verify:check)
            }
        }
        try await activity(verify:check)
        try await calculationCard(verify:check)
        try await repairProgram(verify:check)
        if LocalProgram.available { try await calculation(verify:check) }
        return results
    }

    private static func checkDirectActions(_ verify:(Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), m = trial.model
        defer {
            for id in m.detachedIDs { m.removePresentation(id) }
            trial.finish()
        }
        m.onCommandPanel = { _,_ in }
        m.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        m.settings.useFast = true
        var full = 0, quick = 0, pick = "new_stopwatch"
        var offered = Date.distantPast, state = [[String:Any]]()
        m.commandUnderstandingCheck = { _ in full += 1; throw PipelineFailure.interpretation }
        m.projectDecisionCheck = { data, choices in
            offered = Date()
            state = data["projects"] as? [[String:Any]] ?? []
            quick += 1
            guard choices[pick] != nil else { throw PipelineFailure.interpretation }
            try await Task.sleep(for:.milliseconds(80))
            return TriageChoice(type:"choice",choice:pick,confidence:1,
                probabilities:Dictionary(uniqueKeysWithValues:choices.keys.map { ($0,$0 == pick ? 1.0 : 0.0) }))
        }
        let before = Date()
        try await enter("启动秒表",in:m)
        guard let task = m.sideTasks.first,
              let origin = task.taskSurface?.runtime?.sources.first?.anchor else { throw PipelineFailure.presentation }
        try verify(quick == 1 && full == 0 && origin >= before.timeIntervalSince1970 && origin <= offered.timeIntervalSince1970,
                   "A new elapsed source counts from submission, before the first decision returns")
        let id = task.id
        m.cardAction(id,action:"hold",value:nil)
        var snapshot = CommandSnapshot(m,owner:nil,forced:false)
        snapshot.includeSavedProjects(m)
        guard let handle = snapshot.targets.first(where:{$0.value.id == id})?.key,
              let paused = m.sideTasks.first?.runtimeState?.pausedAt else { throw PipelineFailure.targetUnavailable }
        pick = "progress_" + handle
        try await enter("从这个开始",in:m)
        guard case .exchange(_,let options) = m.dialogue, options.count == 2 else { throw PipelineFailure.interpretation }
        try verify(quick == 2 && full == 0 && state.first?["runtimePhase"] as? String == "paused"
                   && m.sideTasks.first?.runtimeState?.pausedAt == paused, "A paused target keeps progress until a bound answer")
        m.chooseDialogue(0)
        await m.dialogueJob?.value
        try verify(quick == 2 && full == 0 && m.sideTasks.count == 1 && m.sideTasks.first?.id == id &&
                   m.sideTasks.first?.runtimeState?.phase == .running, "A chosen resume uses the exact paused object with no new inference")
        let stale = CommandDecision(action:.control,target:handle,operation:"restart")
        try verify((try? snapshot.resolve(stale,in:m)) == nil, "A decision for an earlier runtime phase cannot reset a resumed object")
    }

    private static func cardAndFile(fileFirst:Bool, verify:(Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer {
            for id in model.detachedIDs { model.removePresentation(id) }
            for file in model.sideTasks.compactMap(\.workFile) { file.discardUnpublished() }
            trial.finish()
        }
        model.settings.useFast = false
        model.onCommandPanel = { _,_ in }
        let deliveries: [[String:Any]] = [
            ["result":"Editable label","evidence":"project","target":"new","interactions":["edit"]],
            ["result":"Original text","evidence":"file","filename":"original.txt"]
        ]
        func proposal(file:Bool, first:Bool) -> [String:Any] {
            var args: [String:Any] = file ? [
                "goal":1,"filename":"original.txt","code":"return {content:'Birch'}"
            ] : [
                "goal":0,"title":"Label","usage":"Edit the label.","actions":[],"state":["label":"Birch"],
                "app":[
                    "html":"<main><label>Label<input id='tag'></label></main>",
                    "script":"const t=document.querySelector('#tag'),set=bindState(s=>t.value=s.label);t.oninput=()=>set({label:t.value});",
                    "checks":[["selector":"#tag","value":"Elm","expect":["label":"Elm"],"goal":"edit"] as [String:Any]]
                ] as [String:Any]
            ]
            if first { args["deliveries"] = deliveries }
            args["complete"] = !first
            let call = RequestStep(tool:file ? "write_document" : "present_ui",arguments:JSONText.encode(args)).call
            return ["tool_calls":[call]]
        }
        var calls = 0
        model.commandToolCheck = { _,_ in
            calls += 1
            guard calls == 1 else { throw PipelineFailure.interpretation }
            return proposal(file:fileFirst,first:true)
        }
        model.agent.completionOverride = { _ in
            calls += 1
            guard calls == 2 else { throw PipelineFailure.execution }
            return proposal(file:!fileFirst,first:false)
        }
        try await enter("Make an editable label reading Birch and save its initial text as original.txt.",in:model)
        for run in model.commandRuns { await run.job?.value }
        guard let card = model.sideTasks.first(where:{ $0.taskSurface?.markup.program != nil }),
              let file = model.sideTasks.compactMap(\.workFile).first else { throw PipelineFailure.presentation }
        try file.verifyContents()
        let original = try String(contentsOf:file.existingURL(),encoding:.utf8)
        try verify(calls == 2 && model.sideTasks.count == 2 && model.detachedIDs == [card.id] &&
                   file.name == "original.txt" && original == "Birch" && card.state["label"] == original,
                   "A new editable card opens with its separate file intact (file first: \(fileFirst))")
    }

    private static func repairProgram(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer {
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.useFast = false
        model.onCommandPanel = { _,_ in }
        let html = "<main><output id='n'></output><button id='add'>Add a tray</button></main>"
        let script = """
            const update=bindState(s=>document.querySelector('#n').textContent=s.items);
            document.querySelector('#add').onclick=()=>update({items:String(Number(state.items)+1)});
            """
        let step: [String:Any] = ["selector":"#add","resultSelector":"#n","text":"12","goal":"add","expect":["items":"12"]]
        let input: [String:Any] = [
            "deliveries":[["result":"Packing tool","target":"new","evidence":"project","interactions":["add"]] as [String:Any]],
            "title":"Trays","usage":"Add trays of four.","complete":true,"state":["items":"8"],
            "app":["html":html,"script":script,"checks":[step],"valueKey":"items"] as [String:Any]
        ]
        var decisions = 0, corrections = 0
        model.commandToolCheck = { _,_ in
            decisions += 1
            guard decisions == 1 else { throw PipelineFailure.interpretation }
            return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(input)).call]]
        }
        model.agent.completionOverride = { _ in
            corrections += 1
            // The launcher may already own a progress slot. It cannot expose
            // any program or file from the rejected proposal.
            guard corrections == 1, let failed = model.agent.failedStep, failed.retainedApp != nil,
                  model.sideTasks.allSatisfy({ $0.taskSurface == nil && $0.workFile == nil }) else {
                throw PipelineFailure.execution
            }
            let change = ["part":"script","find":"+1","replace":"+4"]
            for invalid in [
                ["edits":[change,["part":"script","find":"missing","replace":""]]] as [String:Any],
                ["edits":[["part":"script","find":"querySelector","replace":""]]],
                ["edits":[["part":"checks","find":"12","replace":"9"]]],
                ["edits":[change],"app":["checks":[]]],
                ["edits":[change],"state":["items":"99"]]
            ] {
                guard (try? failed.repaired(["changes":invalid])) == nil else {
                    throw AppError.message("An ambiguous or conflicting correction was accepted")
                }
            }
            return ["tool_calls":[RequestStep(tool:"repair_step",arguments:JSONText.encode(["changes":["edits":[change]]])).call]]
        }
        try await enter("Track packing. Start with eight items and add four for each new tray.", in:model)
        await model.commandRuns.first?.job?.value
        guard let task = model.sideTasks.first, let surface = task.taskSurface, let app = surface.markup.program else {
            throw PipelineFailure.presentation
        }
        let result = try await CardAppProbe.operate(surface,steps:[.init(selector:"#add"),.init(selector:"#add")],preview:false)
        try verify(decisions == 1 && corrections == 1 && model.sideTasks.count == 1 && task.state["items"] == "8" &&
                   app.html == html && app.script == script.replacingOccurrences(of:"+1",with:"+4") &&
                   app.checks.count == 1 && app.checks.first?.expect == ["items":"12"] && result.patch["items"] == "16",
                   "One local repair keeps the failed program's checks and inputs, then the published control works twice")
    }

    private static func calculationCard(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer {
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.useFast = false
        model.onCommandPanel = { _,_ in }
        var decisions = 0, followups = 0
        model.commandToolCheck = { _, tools in
            decisions += 1
            guard decisions == 1, tools.contains(where: {
                ($0["function"] as? [String:Any])?["name"] as? String == "run_code"
            }) else { throw PipelineFailure.interpretation }
            let start: [String:Any] = [
                "deliveries":[["result":"Total distance","evidence":"project","target":"new"]],
                "code":"return {state:{distance:String(input.laps*input.meters)}}",
                "input":["laps":37,"meters":49]
            ]
            return ["tool_calls":[RequestStep(tool:"run_code",arguments:JSONText.encode(start)).call]]
        }
        model.agent.completionOverride = { turns in
            followups += 1
            let receipts = turns.compactMap { turn -> String? in
                guard turn["role"] as? String == "tool", let content = turn["content"] as? String,
                      let row = try? JSONSerialization.jsonObject(with:Data(content.utf8)) as? [String:Any] else { return nil }
                return row["run_id"] as? String
            }
            guard followups == 1, let receipt = receipts.first else { throw PipelineFailure.execution }
            let output: [String:Any] = [
                "title":"Relay distance","run_id":receipt,"complete":true,"state":["distance":"fabricated"],
                "form":["outputs":[["key":"distance","label":"Meters"]],"compactKey":"distance"] as [String:Any]
            ]
            return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(output)).call]]
        }
        try await enter("Make a distance card for 37 laps at 49 meters each.", in:model)
        await model.commandRuns.first?.job?.value
        guard let card = model.sideTasks.first, let view = model.work.view(card.id),
              let saved = WorkRepository(defaults:model.preferences).artifact(view.selected) else {
            throw PipelineFailure.presentation
        }
        try verify(decisions == 1 && followups == 1 && model.sideTasks.count == 1 &&
                   card.state["distance"] == "1813" && saved.values["distance"] == "1813" &&
                   model.work.snapshot.goals.values.contains(where: { $0.status == .completed }),
                   "Return displays and saves the verified calculation even when the model supplies a conflicting value")
    }

    private static func calculation(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer {
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.useFast = false
        model.onCommandPanel = { _,_ in }
        var decisions = 0, followups = 0
        func names(_ tools:[[String:Any]]) -> Set<String> {
            Set(tools.compactMap { ($0["function"] as? [String:Any])?["name"] as? String })
        }
        model.commandToolCheck = { _,tools in
            decisions += 1
            let options = names(tools)
            guard decisions == 1, options.isSuperset(of:["resolve_command","run_python","run_code"]),
                  !options.contains("publish_files"), !options.contains("run_command") else {
                throw AppError.message("Unexpected first-step capabilities")
            }
            let start:[String:Any] = [
                "deliveries":[["result":"A binary lookup table","evidence":"file"]],
                "code":"from pathlib import Path\nPath('squares.bin').write_bytes(bytes(i*i for i in range(7)))"
            ]
            return ["tool_calls":[RequestStep(tool:"run_python",arguments:JSONText.encode(start)).call]]
        }
        model.agent.completionOverride = { _ in
            followups += 1
            guard followups == 1, let agent = RequestRun.current?.agent,
                  names(agent.offeredTools(for:agent.requestIntent)).contains("publish_files") else {
                throw PipelineFailure.execution
            }
            let output:[String:Any] = [
                "title":"Square table","files":["squares.bin"],"complete":true,"setup":"",
                "checks":[["requirement":"Exact squares in order",
                           "expression":"list(files['squares.bin']) == [0,1,4,9,16,25,36]"]]
            ]
            return ["tool_calls":[RequestStep(tool:"publish_files",arguments:JSONText.encode(output)).call]]
        }
        try await enter("Save squares from zero through six as one byte each in squares.bin", in:model)
        await model.commandRuns.first?.job?.value
        let file = model.attachments(for:model.sideTasks.first?.id).first
        let data = try file.map { try Data(contentsOf:model.attachmentURL($0)) }
        try verify(decisions == 1 && followups == 1 && model.sideTasks.count == 1 &&
                   file?.name == "squares.bin" && data == Data([0,1,4,9,16,25,36]),
                   "Return runs the model's isolated calculation, then verifies and delivers its file without tool discovery")
    }

    private static func activity(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { model.commandToolCheck = nil; trial.finish() }
        model.settings.useFast = true
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        let id = try model.startTimer(seconds:1800,title:"Separate task")
        let old = MusicTrack(id:"aBCdef12_34", title:"Evening")
        var player = SideTask(kind:.web,title:"Studio")
        player.musicSessionRole = .shared
        player.musicQueue = MusicQueue(current:old)
        player.sourceURL = old.url
        var other = player
        other.id = UUID()
        other.title = "Workshop"
        other.playing = true
        model.sideTasks += [other,player]
        model.selectedTaskID = other.id
        var snapshot = CommandSnapshot(model,owner:nil,forced:false)
        snapshot.includeSavedProjects(model)
        guard let key = snapshot.targets.first(where: { $0.value.id == player.id })?.key,
              let timer = snapshot.targets.first(where: { $0.value.id == id })?.key else { throw AppError.message("Activity fixture is missing from the command snapshot") }
        var quick = 0
        model.projectDecisionCheck = { _,options in
            quick += 1
            var scores = options.mapValues { _ in 0.0 }
            scores["plan"] = 0.6
            scores[timer] = 0.4
            return TriageChoice(type:"choice",choice:"plan",confidence:0.6,probabilities:scores)
        }
        for (request,operation) in [("播放 lofi","play"),("在 Studio 换成室内乐","stop")] {
            var count = 0
            model.commandToolCheck = { _,tools in
                count += 1
                let command = tools.compactMap { $0["function"] as? [String:Any] }
                    .first { $0["name"] as? String == "resolve_command" }
                guard let schema = command?["parameters"] as? [String:Any],
                      let props = schema["properties"] as? [String:Any],
                      let operations = props["operation"] as? [String:Any],
                      let ids = (operations["enum"] as? [Any])?.compactMap({ $0 as? String }),
                      ids.contains("pause"), !ids.contains("play"),
                      !ids.contains("next") else { throw AppError.message("The operation schema must advertise valid signals without inventing queue entries") }
                let bad = ["action":"control","target":key,"operation":operation]
                let valid = ["selection":"style","query":request,"placement":"replace","activityTarget":key]
                return ["tool_calls":[RequestStep(tool:count == 1 ? "resolve_command" : "find_music",
                    arguments:JSONText.encode(count == 1 ? bad : valid)).call]]
            }
            let goal = GoalSubmission(request:request,history:[])
            let result = try await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
                try await goal.firstStep(in:model,snapshot:snapshot)
            }
            let destination = try snapshot.resolve(result,in:model)
            let raw = try StructuredResponse.arguments(result.initialCall?.response ?? [:], named:"find_music")
            let music = try JSONDecoder().decode(MusicRequest.self, from:Data(raw.utf8))
            try verify(count == 2 && destination == player.id && music.selection == .style && music.query == request &&
                       model.sideTasks.last?.musicQueue == player.musicQueue && model.sideTasks.first(where: { $0.id == other.id })?.playing == true,
                       "The model repairs \(operation) into an input for its own target before dispatch")
        }
        try verify(quick == 2, "Each independent command reaches the optional preview once")
    }
    #endif
}
