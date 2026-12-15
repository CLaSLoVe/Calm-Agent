#if DEBUG
import AppKit
import WebKit
import SwiftUI

@MainActor
enum DeliveryPerformanceCheck {
    private static func installedCommands() async throws -> [String] {
        let request = "Open a quick note"
        let blank = #"{"action":"everyday","operation":"note","message":""}"#
        let declared = #"{"action":"everyday","operation":"note","message":"","deliveries":[{"result":"Quick note","evidence":"project","target":"new"}]}"#
        let conflict = #"{"action":"everyday","operation":"note","deliveries":[{"result":"Draft","evidence":"project","target":"new"},{"result":"Copy","evidence":"file"}]}"#
        let unknown = #"{"action":"everyday","operation":"unregistered-id"}"#

        func submit(_ text:String, _ response:String, repair:String? = nil,
                    expect:[String:String] = [:], reject:String? = nil, edit:Bool = false) async throws {
            let trial = FreshExperiment(), model = trial.model
            let launcher = edit || reject == "action_delivery_conflict" ? GoalProtocolCheck.launcher(model) : nil
            defer {
                launcher?.commandPanel?.orderOut(nil)
                launcher?.panel.orderOut(nil)
                for id in model.detachedIDs { model.removePresentation(id) }
                trial.finish()
            }
            model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
            model.settings.useFast = false
            var calls = 0, correction = ""
            model.commandUnderstandingCheck = { turns in
                calls += 1
                if calls == 1 { return response }
                correction = turns.last?["content"] as? String ?? ""
                return repair ?? response
            }
            model.selectChat(true,restoreFocus:false)
            if let launcher {
                try await GoalProtocolCheck.enter(text,model:model,launcher:launcher)
            } else {
                model.command = text
                model.sendCommand()
                await model.dialogueJob?.value
            }
            let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
            let repairs = events.filter { $0["event"] as? String == "structured_repair" }
            let retry = repair != nil || reject != nil
            guard calls == (retry ? 2 : 1), repairs.count == (retry ? 1 : 0) else {
                throw AppError.message("Unexpected decision count \(calls) for \(text)")
            }
            if retry {
                guard let field = repairs.first?["fieldPath"] as? String, correction.contains(field),
                      !correction.contains("additionalProperties") else { throw AppError.message("Missing targeted repair") }
            }
            if let reject {
                guard let event = events.last(where:{ $0["event"] as? String == "structured_rejected" }),
                      event["reasonCode"] as? String == reject, event["choice"] as? String == "everyday",
                      !JSONText.encode(event).contains("unregistered-id"),
                      model.sideTasks.isEmpty, model.work.snapshot.artifacts.isEmpty,
                      model.retryHint == text else { throw AppError.message("Unsafe or unexplained command rejection \(reject)") }
                if let panel = launcher?.commandPanel {
                    try await GoalProtocolCheck.waitFor { panel.isVisible && panel.frame.height > 60 }
                    try await Task.sleep(for:.milliseconds(320))
                    try await SideScreenCheck.snapshot(panel,path:"/tmp/orvlet-delivery-conflict.png")
                }
                model.acceptRetryHint()
                guard model.command == text else { throw AppError.message("The request did not restore") }
                return
            }
            guard model.sideTasks.count == 1, model.retryHint == nil,
                  let card = model.sideTasks.first, let view = model.work.view(card.id),
                  let item = model.work.artifact(view.selected),
                  expect.allSatisfy({ item.values[$0.key] == $0.value }) else {
                throw AppError.message("Missing or incorrect stored project for \(text)")
            }
            if let launcher {
                let web = try await GoalProtocolCheck.deliveredWeb(card.id,model:model,launcher:launcher,containing:["Clear"])
                let entered = try await web.callAsyncJavaScript("""
                const field = document.querySelector('textarea');
                if (!field || field.value || field.readOnly || field.disabled || !field.getClientRects().length) return false;
                field.focus(); field.value = 'Violet'; field.dispatchEvent(new Event('input',{bubbles:true}));
                return field.value === 'Violet';
                """,arguments:[:],in:nil,contentWorld:.page)
                guard entered as? Bool == true else { throw AppError.message("No editable blank field") }
                try await GoalProtocolCheck.waitFor { model.work.artifact(view.selected)?.values["body"] == "Violet" }
                guard WorkRepository(defaults:model.preferences).artifact(view.selected)?.values["body"] == "Violet" else {
                    throw AppError.message("The editor lost the first edit")
                }
                let image = try await web.takeSnapshot(configuration:nil)
                if let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data:tiff) {
                    try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:"/tmp/orvlet-first-edit.png"))
                }
            }
        }
        try await submit(request,#"{"action":"everyday","operation":"note"}"#,expect:["body":""])
        try await submit(request,blank,expect:["body":""],edit:true)
        try await submit(request,declared,expect:["body":""])
        try await submit("给我一张空白清单",#"{"action":"everyday","operation":"checklist","items":[]}"#,expect:["rows":"[]"])
        try await submit("Start a fresh jotting with this label",#"{"action":"everyday","operation":"note","message":"  C-7  "}"#,expect:["body":"  C-7  "])
        try await submit("Give me somewhere to jot things down",unknown,repair:blank,expect:["body":""])
        try await submit("Open a project",unknown,reject:"unavailable_operation")
        try await submit("Use the selected project",#"{"action":"everyday","operation":"counter","target":"t0"}"#,reject:"new_copy_target")
        try await submit("Use these items",#"{"action":"everyday","operation":"counter","items":["Keep"]}"#,reject:"unsupported_input")
        try await submit("Keep the list",#"{"action":"everyday","operation":"checklist","items":["A"," "]}"#,reject:"blank_input")
        try await submit("Open a draft and export a copy",conflict,reject:"action_delivery_conflict")
        try await submit("Make a tool with sound",#"{"action":"everyday","operation":"counter","deliveries":[{"result":"Sound","evidence":"project","target":"new","signals":["audio"]}]}"#,reject:"action_delivery_conflict")
        return ["Bar opens one editable blank project with omitted, empty or redundant creation details and stores the first WebKit edit",
                "Optional collection input and exact text are preserved, invalid operations get one field-specific correction",
                "Additional deliverables, signals, invalid content and conflicting targets cannot be silently dropped. Right arrow restores the request"]
    }

    private static func queuedEdits() async throws -> String {
        let trial = FreshExperiment(), model = trial.model, id = UUID()
        defer {
            model.agent.completionOverride = nil
            for task in model.detachedIDs { model.removePresentation(task) }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1", model:"fixture")
        model.settings.useFast = false
        let form = TaskForm(inputs:[],outputs:[.init(key:"n",label:"Value")],buttons:[],compactSubject:"Before",compactKey:"n")
        try model.commitTaskSurface(TaskSurface(title:"Before",markup:try form.markup(),fields:[],actions:[],state:["n":"17"]),id:id,ticket:nil)
        guard let key = model.work.view(id)?.selected, let original = model.work.artifact(key) else { throw PipelineFailure.execution }
        var calls = 0
        func submit(_ title:String) {
            let text = "Rename this to " + title
            let output = DeliveryGoal(result:text,evidence:.project,target:"t0",binding:.init(artifact:key,revision:original.revision))
            let intent = RequestIntent(kind:.general,targetTaskID:id.uuidString)
            model.submitTaskRequest(text,taskID:id,messageID:model.appendMessage(text,isUser:true,taskID:id),
                prepared:PreparedRequest(text:text,intent:intent,triage:nil,model:model,explicitSelection:true),
                goal:GoalSubmission(deliveries:[output],request:text,history:[]))
        }
        model.agent.completionOverride = { _ in
            calls += 1
            guard calls <= 2, model.commandRuns.count == 1 else { throw PipelineFailure.execution }
            if calls == 1 {
                submit("Second")
                guard model.queuedTaskRequests.first?.queuedEdit == key else { throw PipelineFailure.execution }
            } else if model.work.artifact(key)?.title != "First" { throw PipelineFailure.execution }
            let args:[String:Any] = ["title":calls == 1 ? "First" : "Second","patch":true,"goal":0,"complete":true]
            return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(args)).call]]
        }
        submit("First")
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty }
        guard calls == 2, model.queuedTaskRequests.isEmpty, model.work.view(id)?.selected == key,
              model.work.artifact(key)?.title == "Second", model.work.artifact(key)?.values["n"] == "17",
              model.work.snapshot.goals.values.filter({ $0.status == .completed }).count == 2 else {
            throw AppError.message("Two edits did not finish serially on the bound card (\(calls) decisions)")
        }
        return "A second edit waits for the first and starts from its verified version without another model turn"
    }

    static func run() async throws -> [String] {
        var notes = try await installedCommands()
        notes.append(try await queuedEdits())
        for mode in ["before", "after", "explicit", "bound", "implicitFinish", "partial"] {
            let test = FreshExperiment(), model = test.model
            defer {
                model.agent.completionOverride = nil
                for id in model.detachedIDs { model.removePresentation(id) }
                test.finish()
            }
            let id = UUID(), other = mode == "bound"
            model.settings.main = Endpoint(baseURL:"https://example.invalid/v1", model:"fixture")
            model.settings.useFast = false
            let title = other ? "Sample A" : "Stock", updated = other ? "Blue group" : "Inventory"
            let count = other ? "37" : "12"
            let form = TaskForm(inputs:[],outputs:[.init(key:"count",label:"Count")], buttons:[], compactSubject:title, compactKey:"count")
            let surface = TaskSurface(title:title,markup:try form.markup(),fields:[],actions:[],state:["count":count])
            try model.commitTaskSurface(surface,id:id,ticket:nil)
            guard let key = model.work.view(id)?.selected, let version = model.work.artifact(key)?.revision else { throw PipelineFailure.execution }
            model.openTaskConversation(id)
            model.commandUnderstandingCheck = { _ in
                var goals = [["result":"Rename to " + updated, "evidence":"project","target":"t0"]]
                if mode == "partial" { goals.append(["result":"Export count","evidence":"file"]) }
                return JSONText.encode(["action":"task","target":"t0","deliveries":goals])
            }
            var decisions = 0
            model.agent.completionOverride = { _ in
                decisions += 1
                if mode == "before" || decisions > 1 { throw URLError(.timedOut) }
                var args:[String:Any] = ["title":updated,"patch":true]
                if !other { args["goal"] = 0 }
                if mode != "implicitFinish" { args["complete"] = mode == "explicit" }
                return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(args)).call]]
            }
            model.command = other ? "保留读数，样品卡换个名字叫 Blue group。" : "Rename Stock to Inventory" + (mode == "partial" ? " and export count.txt" : "")
            model.sendCommand()
            await model.dialogueJob?.value
            for run in model.commandRuns { await run.job?.value }
            let saved = WorkRepository(defaults:model.preferences)
            let reply = model.messages.last(where:{ !$0.isUser })
            let delivered = reply?.receipt.flatMap { saved.snapshot.goals[$0.goal]?.status } == .completed
            let expected = mode != "before" && mode != "partial"
            guard delivered == expected, saved.view(id)?.title == (mode == "before" ? title : updated),
                  saved.artifact(key)?.values["count"] == count,
                  saved.artifact(key)?.revision == version + (mode == "before" ? 0 : 1),
                  decisions == (["explicit","implicitFinish","before"].contains(mode) ? 1 : 2) else {
                throw AppError.message("Delivery \(mode) calls \(decisions), delivered \(delivered), \(reply?.text ?? "-")")
            }
            notes.append("Verified edit \(mode) with \(decisions) decisions, stored version, values and reply receipt")
        }
        #if canImport(Sparkle)
        let current = WebKitRelease(draft:false, prerelease:false, tag_name:"v1.13.0", assets:[])
        let next = WebKitRelease(draft:false, prerelease:false, tag_name:"v1.15.0", assets:[.init(name:"Ferrila-WebKit.xml")])
        guard try current.availability(installed:"1.14.0") == .current,
              try next.availability(installed:"1.14.0") == .signedFeed,
              try current.availability(installed:"1.9.0") == .missingFeed else { throw PipelineFailure.execution }
        func release(_ tag:String, _ build:Int, beta:Bool = true, draft:Bool = false) -> WebKitRelease {
            .init(draft:draft, prerelease:beta, tag_name:"v" + tag,
                  assets:[.init(name:"Ferrila-WebKit.xml"),.init(name:"Ferrila-WebKit-\(tag)-\(build).zip")])
        }
        let stable = release("1.14.5",59,beta:false), final = release("1.15.0",63,beta:false)
        let list = [release("1.15.0-beta.3",62,draft:true),release("1.15.0-beta.2",61),
                    release("1.15.0-beta.1",60),release("1.16.0",80), release("1.16.0-beta.1/extra",81),
                    release("1.16.0-beta.2",82,beta:false),release("1.13.0-beta.4",83)]
        let second = WebKitRelease.Availability.betaFeed("https://github.com/CLaSLoVe/Calm-Agent/releases/download/v1.15.0-beta.2/Ferrila-WebKit.xml")
        guard try stable.choose(installed:"1.14.5",build:59,includeBeta:false,releases:list) == .signedFeed,
              try stable.choose(installed:"1.14.5",build:59,includeBeta:true,releases:list) == second,
              try stable.choose(installed:"1.15.0",build:60,includeBeta:true,releases:list) == second,
              try stable.choose(installed:"1.15.0",build:60,includeBeta:false,releases:list) == .current,
              try stable.choose(installed:"1.15.0",build:61,includeBeta:true,releases:list) == .current,
              try final.choose(installed:"1.15.0",build:60,includeBeta:true,releases:list) == .signedFeed,
              try final.choose(installed:"1.15.0",build:60,includeBeta:false,releases:list) == .signedFeed
        else { throw AppError.message("Stable and beta update routes crossed or regressed") }
        notes.append("Stable ignores prereleases. Opt-in selects the highest valid beta build, opt-out waits for stable without downgrade")
        let trial = FreshExperiment(), preferences = trial.model
        defer { trial.finish() }
        let updates = preferences.updates
        for selector in ["allowedChannelsForUpdater:", "feedURLStringForUpdater:", "updater:didFinishUpdateCycleForUpdateCheck:error:"] {
            guard updates.responds(to:NSSelectorFromString(selector)) else { throw AppError.message("Missing Sparkle hook " + selector) }
        }
        updates.start(preferences)
        let host = NSHostingView(rootView: WebKitUpdateRow(model:preferences,updates:updates))
        host.frame = NSRect(x:0,y:0,width:300,height:120)
        let panel = NSPanel(contentRect:NSRect(x:-21000,y:-21000,width:300,height:120),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.contentView = host
        defer { panel.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await GoalProtocolCheck.waitFor { DebugHarness.accessibleElement("webkit-beta-updates",in:host) != nil }
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard !updates.beta, let toggle = DebugHarness.accessibleElement("webkit-beta-updates", in:host),
              toggle.responds(to:press) else { throw AppError.message("Beta opt-in missing from update settings") }
        _ = toggle.perform(press)
        try await GoalProtocolCheck.waitFor { updates.beta }
        let reopened = WebKitUpdates()
        reopened.start(preferences)
        guard reopened.beta, !updates.checking, updates.automatic else { throw PipelineFailure.execution }
        reopened.beta = false
        guard !updates.beta else { throw PipelineFailure.execution }
        notes.append("Beta checkbox is off by default and remembers opt-in and opt-out independently of automatic checks")
        #endif
        return notes
    }

    static func activities() async throws -> [String] {
        var app = CardProgram(html:"<button id='go'>Start</button>",
            script:"document.querySelector('#go').onclick=e=>e.target.textContent='Running'",
            checks:[.init(selector:"#go",text:"Running")])
        func card() throws -> TaskSurface {
            try TaskSurface(title:"Pulse",markup:app.markup(),fields:[],actions:[],state:[:])
        }
        try await CardAppProbe.verify(card())
        let required: Set<ProjectSignal> = [.audio,.activity,.pulse]
        do {
            try await CardAppProbe.verify(card(),required:required)
            throw AppError.message("Changing a label passed as ongoing output")
        } catch let e as ToolArgumentError where e.checkFailure == .coverage {}
        app.script = """
        document.querySelector('#go').onclick=e=>{
          const ctx=new AudioContext(), osc=ctx.createOscillator();
          osc.connect(ctx.destination);osc.start();osc.stop(ctx.currentTime+.18);
          e.target.textContent='Running';
        }
        """
        try await CardAppProbe.verify(card(),required:[.audio])
        app.checks.append(.init(selector:"#go",text:"Paused"))
        app.script = """
        const button=document.querySelector('#go');let timer, n=0;
        function tick(){const strong=n++%4===0;activity('running','120 BPM',strong?1:.45);
          playSound(strong?880:440,.04,strong?.23:.12,strong?'triangle':'sine')}
        function toggle(){if(timer){clearInterval(timer);timer=null;button.textContent='Paused';activity('paused','120 BPM')}
          else{button.textContent='Running';tick();timer=setInterval(tick,500)}}
        onToggle(toggle);button.onclick=toggle;
        """
        try await CardAppProbe.verify(card(),required:required)
        var prepared:[String:Any] = ["app":try JSONSerialization.jsonObject(with:JSONEncoder().encode(app))]
        let scope = ToolExecutionContext()
        scope.requiredSignals = required
        try ToolExecutionScope.$current.withValue(scope) { try CardProgram.expand(&prepared) }
        let savedMarkup = try JSONDecoder().decode(CardMarkup.self,from:JSONSerialization.data(withJSONObject:prepared["markup"] as Any))
        guard let persisted = savedMarkup.program, Set(persisted.signals ?? []) == required else { throw PipelineFailure.execution }
        let relaxed = ToolExecutionContext()
        relaxed.requiredSignals = []
        var revised:[String:Any] = ["appEdit":["css":"button{border-radius:6px}"]]
        try ToolExecutionScope.$current.withValue(relaxed) { try CardProgram.expand(&revised,previous:persisted) }
        let replaced = try JSONDecoder().decode(CardMarkup.self,from:JSONSerialization.data(withJSONObject:revised["markup"] as Any))
        guard let change = replaced.program, change.signals == nil, change.script == app.script else { throw PipelineFailure.execution }
        app.script = app.script.replacingOccurrences(of:"strong?.23:.12",with:".18")
        try await CardAppProbe.verify(card(),required:required)
        var legacy = try JSONSerialization.jsonObject(with:JSONEncoder().encode(app)) as! [String:Any]
        legacy["signals"] = ["contrast","activity","pulse"]
        let migrated = try JSONDecoder().decode(CardProgram.self,from:JSONSerialization.data(withJSONObject:legacy))
        guard Set(migrated.signals ?? []) == required, migrated.script == app.script else { throw PipelineFailure.execution }
        try await CardAppProbe.verify(TaskSurface(title:"Legacy",markup:migrated.markup(),fields:[],actions:[],state:[:]))
        app.script = app.script.replacingOccurrences(of:".04,.18",with:".04,0")
        do {
            try await CardAppProbe.verify(card(),required:[.audio])
            throw AppError.message("Silent samples were accepted as non-silent output")
        } catch let e as ToolArgumentError where e.checkFailure == .coverage {}
        app.script = """
        const button=document.querySelector('#go');let timer, n=0;
        const toggle=()=>{if(timer){clearInterval(timer);timer=null;button.textContent='Paused';activity('paused',String(n))}
        else{button.textContent='Running';activity('running',String(n));timer=setInterval(()=>activity('running',String(++n)),320)}};
        onToggle(toggle);button.onclick=toggle;
        """
        try await CardAppProbe.verify(card(),required:[.activity])
        let test = FreshExperiment(), model = test.model
        let id = UUID()
        defer {
            model.floatingWindows.discardActivity(id)
            for key in model.detachedIDs { model.removePresentation(key) }
            test.finish()
        }
        try model.commitTaskSurface(card(),id:id,ticket:nil)
        guard let task = model.sideTasks.first(where: { $0.id == id }) else { throw PipelineFailure.presentation }
        let page = CardDocumentHost.Page(CardDocument(model:model,task:task,container:.sideScreen))
        defer { page.invalidate() }
        guard case .program(_,let coordinator) = page.content,
              let web = page.view.subviews.first as? WKWebView else { throw PipelineFailure.presentation }
        page.view.frame = NSRect(x:0,y:0,width:300,height:240)
        let panel = NSPanel(contentRect:page.view.frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.isReleasedWhenClosed=false
        panel.contentView = page.view
        defer { panel.contentView = nil; panel.close() }
        try await GoalProtocolCheck.waitFor { coordinator.session.ready }
        try await CardAppProbe.click(web,"#go")
        try await GoalProtocolCheck.waitFor { model.projectActivities[id]?.phase == .running }
        guard let signal = model.projectActivities[id] else { throw PipelineFailure.presentation }
        let first = signal.reading
        panel.contentView = nil
        model.floatingWindows.foldOrInvalidate(page)
        try await GoalProtocolCheck.waitFor { signal.reading != first }
        var same = task
        same.title = "East lane"
        let another = SideTask(kind:.workspace,title:"West lane")
        let other = ProjectActivity()
        other.update(.paused,reading:signal.reading,pulse:0,toggle:true)
        let strip = NSHostingView(rootView: VStack(spacing:6) {
            CalmTaskControl(model:model,task:same)
            ProjectActivityControl(model:model,task:another,signal:other)
                .frame(width:120,height:34).background(Color.secondary.opacity(0.06),in:RoundedRectangle(cornerRadius:10))
            #if canImport(Sparkle)
            WebKitUpdateRow(model:model,updates:model.updates).padding(.top,8).frame(width:288)
            #endif
        }.padding(14).background(CalmVisualStyle.windowFill(.light)).environment(\.colorScheme,.light))
        panel.contentView = strip
        panel.setContentSize(strip.fittingSize)
        try await Task.sleep(for:.milliseconds(100))
        strip.layoutSubtreeIfNeeded()
        try await SideScreenCheck.snapshot(panel,path:"/tmp/orvlet-folded-activity.png")
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard let control = DebugHarness.accessibleElement("activity-toggle-" + id.uuidString,in:strip),
              control.responds(to:press) else { throw AppError.message("Missing live capsule control") }
        _ = control.perform(press)
        try await GoalProtocolCheck.waitFor { signal.phase == .paused }
        let paused = signal.reading
        try await Task.sleep(for:.milliseconds(490))
        guard paused == signal.reading, model.floatingWindows.takeDocument(id) === page else { throw PipelineFailure.presentation }
        guard let resume = DebugHarness.accessibleElement("activity-toggle-" + id.uuidString,in:strip) else { throw PipelineFailure.presentation }
        _ = resume.perform(press)
        try await GoalProtocolCheck.waitFor { signal.phase == .running && signal.reading != paused }
        guard other.phase == .paused else { throw PipelineFailure.targetUnavailable }
        model.floatingWindows.foldOrInvalidate(page)
        model.closeTask(id)
        guard model.projectActivities[id] == nil, model.floatingWindows.takeDocument(id) == nil else { throw PipelineFailure.presentation }
        return ["An independently authored Web Audio oscillator is measured at a silent destination",
                "The same label is sufficient for a local toggle and insufficient for an audible program",
                "Different and uniform levels both work. Legacy requirements still check for non-silent output",
                "A different live counter survives folding, pauses and resumes from its capsule, then stops on close"]
    }
}
#endif
