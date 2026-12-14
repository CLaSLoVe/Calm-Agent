#if DEBUG
import SwiftUI
import WebKit

@MainActor
enum CapabilityCompositionCheck {
    static func run(verify: (Bool, String) throws -> Void) async throws {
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
            try? FileManager.default.removeItem(at:model.attachmentStore.directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let created = try await model.taskCode.run(code:"return {state:{batch:{rows:[{n:7},{n:12}],closed:false}}}")
        let persisted = try TaskValues.decode(created)
        let resumed = try await model.taskCode.run(code:"const b=JSON.parse(state.batch);return {state:{sum:b.closed?0:b.rows.reduce((s,r)=>s+r.n,0)}}",state:persisted)
        try verify(try TaskValues.decode(resumed)["sum"] == "19","A second worker reads the first worker's nested record without losing types")
        try await verifyFormBudget(verify)
        let group = try (1...7).map { index in
            try model.work.retain(title:"Batch \(index)",values:["weight":"\(index)"],definition:WorkDefinition(),design:WorkDesign(),goalID:nil)
        }
        let layout = try model.prepareWorkViews(group,layout:.together,title:"Batches",destination:nil,reminder:nil)
        let summary = try model.surfaceForView(layout[0])
        try verify(summary.state["reading6"] == "7" && summary.markup.bindingKeys.contains("reading6"),
                   "A seventh retained reading remains bound in the joint view")
        try verifyRecovery(verify)
        try await verifyEvolution(model, verify:verify)
        let request = "Keep pasted screenshots together with an editable score. Start at twice the sum of 3 and 4."
        var saved = SideTask(kind: .workspace, title: "Internal")
        saved.taskSurface = try EverydayCard.counter.surface(title: saved.title, chinese: false)
        model.interfaceMemory.remember(saved, purpose: "test@example.invalid")
        try verify(model.interfaceMemory.recipes.contains { $0.id == saved.id }
            && !model.interfaceMemory.catalogue.contains { $0["id"] as? String == saved.id.uuidString },
            "Sensitive recipe purposes stay on the device and out of the model catalogue")
        let snapshot = CommandSnapshot(model, owner: nil, forced: true)
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","deliveries":[{"result":"Scoreboard","evidence":"project","target":"new"}],"criteria":["paste screenshots","change score","start at 14"]}"#
        }
        let choice = try await model.understandCommand(request, snapshot: snapshot)
        try verify(choice.action == .task && choice.newInstance == true && choice.target == nil
            && choice.criteria?.count == 3, "The compound task keeps all requested operations without choosing a preset")
        let run = RequestRun(model: model, forceNewTask: true, submission: GoalSubmission(request: request, history: []))
        try await RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.nativeRequestActive = true
            agent.currentRequest = request
            model.beginAmbientRequest(request, taskID: nil)
            agent.activeTaskID = model.requestCardID ?? UUID()
            let revision = agent.steeringRevision
            @MainActor func execute(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
                try ToolContract.validate(name, args)
                return try await agent.executeWorkspaceTool(name, args, revision: revision)
            }
            let load = try await execute("load_tools", ["family": "workspace", "additionalFamilies": ["custom_layout", "data", "workspace"]])
            let names = Set(load["tools"] as? [String] ?? [])
            try verify(load["families"] as? [String] == ["custom_layout", "data", "workspace"] &&
                names.isSuperset(of: ["run_code", "build_data_tool", "present_ui", "reuse_saved_ui"]) &&
                names.isDisjoint(with: ["control_task","control_media","calendar_create"]), "Combine capabilities without granting access to an unrelated target")
            let before = agent.loadedToolFamilies
            do {
                _ = try await agent.executeWorkspaceTool("load_tools", ["family":"web", "additionalFamilies":["unknown"]], revision: revision)
                throw PipelineFailure.execution
            } catch is ToolArgumentError {}
            try verify(agent.loadedToolFamilies == before, "An invalid capability group loads nothing")
            @MainActor func compute(_ code: String, _ bindings: [[String: String]] = []) async throws -> String {
                let receipt = try await execute("run_code", ["code":code, "runBindings": bindings])
                guard let id = receipt["run_id"] as? String else { throw PipelineFailure.execution }
                return id
            }
            let a = try await compute("return {state:{part:3}}")
            let b = try await compute("return {state:{part:4}}")
            let inputs = [["name":"a","run_id":a,"pointer":"/state/part"], ["name":"b","run_id":b,"pointer":"/state/part"]]
            let references = [["result":group[2].uuidString,"key":"weight","name":"retained"]]
            let cross = try await execute("run_python", [
                "code":"import json; print(json.dumps({'combined':int(inputs['retained'])+inputs['a']+inputs['b']}))",
                "resultBindings":references,"runBindings":inputs])
            try verify((cross["result"] as? [String:Any])?["combined"] as? Int == 10,
                       "Python binds two JavaScript receipts and a retained value from another card")
            let stale = try? await execute("run_python", ["code":"print(0)","resultBindings":[["result":UUID().uuidString,"key":"weight","name":"retained"]]])
            try verify(stale == nil, "A missing card reference cannot silently reuse another value")
            let prior = run.resultIDs
            do {
                _ = try await compute("return {state:{score:input.a}}", inputs)
                throw PipelineFailure.execution
            } catch let error as AppError where error.localizedDescription.contains("runBindings") {}
            try verify(agent.codeReceipt == nil && run.resultIDs == prior, "Unread intermediate results cannot support a delivery")
            do {
                _ = try await execute("run_code", ["code":"return {state:{other:7}}", "answerEvidence":"score", "replyKey":"missing"])
                throw PipelineFailure.execution
            } catch is ToolArgumentError {}
            try verify(agent.codeReceipt == nil && run.resultIDs == prior, "A failed answer has no reusable receipt or artifact")
            let total = try await compute("return {state:{score:2*(input.a+input.b)}}", inputs)
            try verify((agent.codeReceipt?.result["state"] as? [String:Any])?["score"] as? Int == 14,
                       "Two independent worker results feed a later calculation by exact receipt")
            let surface: [String:Any] = [
                "title":"Trial score", "state":["score":"0"], "fields":[String](), "run_id":total, "attachmentTray":true,
                "form":["inputs":[],"outputs":[["key":"score","label":"Score"]],"buttons":[["action":"add","label":"Add one"]],
                        "compactSubject":"Trial score","compactKey":"score"] as [String:Any],
                "actions":[["kind":"code","id":"add","code":"return {state:{score:String(Number(state.score)+1)}}"]],
                "checks":[["action":"add","input":[String:String](),"expected":["score":"15"]] as [String:Any]], "complete":false
            ]
            _ = try await execute("present_ui", surface)
            guard let card = model.sideTasks.first(where: { $0.id == agent.activeTaskID }),
                  let view = model.work.view(card.id) else { throw PipelineFailure.presentation }
            let rebuilt = try model.surfaceForView(view)
            try verify(rebuilt.state["score"] == "14" && rebuilt.attachmentTray == true && card.offersAttachmentTray,
                       "A composed card keeps its verified calculation and native paste tray when reprojected")
            let job = model.performWorkAction(viewID: card.id, action: "add", fields: [:])
            await job?.value
            try verify(model.sideTasks.first(where: { $0.id == card.id })?.state["score"] == "15",
                "A local control works after publication without a model call")
            model.selectTask(card.id, expanded: true)
            let size = NSSize(width: 350, height: 280)
            let panel = ShellPanel(contentRect: NSRect(origin: CGPoint(x: -18000, y: -18000), size: size),
                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: DetailContentView(model: model).frame(width: size.width, height: size.height).background(.white))
            host.sizingOptions = []
            panel.contentView = host
            panel.orderBack(nil)
            defer { panel.orderOut(nil) }
            @MainActor func webView(_ root: NSView) -> WKWebView? {
                if let web = root as? WKWebView { return web }
                for child in root.subviews { if let web = webView(child) { return web } }
                return nil
            }
            var clicked = false
            var rendered = false
            for _ in 0..<120 {
                try await Task.sleep(for: .milliseconds(50))
                guard let web = webView(host) else { continue }
                if !clicked {
                    clicked = (try? await web.evaluateJavaScript("""
                        (()=>{const b=document.querySelector('button[data-action="add"]');
                        if(!b || b.offsetWidth===0 || !document.body.innerText.includes('15')) return false;
                        b.click();return true})()
                        """)) as? Bool == true
                } else if (try? await web.evaluateJavaScript("document.body.innerText.includes('16')")) as? Bool == true {
                    rendered = true
                    break
                }
            }
            try verify(rendered && model.sideTasks.first(where: { $0.id == card.id })?.state["score"] == "16",
                       "Clicking the rendered score button updates both the displayed value and saved card")

            agent.steer("New request")
            do {
                _ = try await agent.executeWorkspaceTool("run_code", ["code":"return {x:input.a}","runBindings": inputs], revision: agent.steeringRevision)
                throw PipelineFailure.execution
            } catch is ToolArgumentError {}
            try verify(agent.codeReceipt == nil, "A new instruction cannot bind calculations from the previous turn")
        }
    }
    private static func verifyFormBudget(_ verify: (Bool,String) throws -> Void) async throws {
        let form = TaskForm(inputs:(1...13).map { .init(key:"x\($0)",label:"Sample \($0)",kind:"number") },
                            outputs:(1...7).map { .init(key:"y\($0)",label:"Group \($0)") },
                            buttons:(1...4).map { .init(action:"set\($0)",label:"Group \($0)") },compactKey:"y1")
        let markup = try form.markup().validated()
        let web = WKWebView(frame:NSRect(x:0,y:0,width:300,height:280))
        defer { web.stopLoading() }
        web.loadHTMLString(HTMLCardView.document(fragment:markup.html,css:markup.css),baseURL:nil)
        let check = """
        (() => {
          const surface = document.querySelector('#surface'), button = document.querySelector('[data-action="set4"]');
          if (!button || !document.querySelector('[data-field="x13"]') || !document.querySelector('[data-bind="y7"]')) return false;
          button.scrollIntoView({block:'center'});
          const rect = button.getBoundingClientRect();
          if (surface.scrollWidth > surface.clientWidth + 1 || document.elementFromPoint(rect.x+5,rect.y+5) !== button) return false;
          let pressed = false;
          button.addEventListener('click', () => pressed = true, {once:true});
          button.click();
          return pressed;
        })()
        """
        for _ in 0..<60 {
            try await Task.sleep(for:.milliseconds(50))
            if (try? await web.evaluateJavaScript(check)) as? Bool == true {
                try verify(true,"A 300px form exposes 13 inputs, seven readings and a reachable fourth action")
                return
            }
        }
        try verify(false,"Extended form did not fit or its fourth action was unreachable")
    }

    private static func verifyRecovery(_ verify: (Bool,String) throws -> Void) throws {
        let suite = FreshExperiment.newSuite()
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let original = WorkRepository(defaults:defaults)
        let kept = try original.retain(title:"Spool",values:["length":"19"],definition:WorkDefinition(),design:WorkDesign(),goalID:nil)
        let unknown = UUID()
        var root = try JSONSerialization.jsonObject(with:defaults.data(forKey:"work.v1")!) as! [String:[Any]]
        root["artifacts"]! += [unknown.uuidString,["future":"unrecognized data"]]
        defaults.set(try JSONSerialization.data(withJSONObject:root),forKey:"work.v1")
        let restored = WorkRepository(defaults:defaults,recoverInterrupted:true)
        try verify(restored.recoveryNeeded && restored.artifact(kept)?.values["length"] == "19",
                   "An incompatible result does not prevent independent work from reopening")
        let next = try restored.retain(title:"Dye",values:["quantity":"3"],definition:WorkDefinition(),design:WorkDesign(),goalID:nil)
        let reopened = WorkRepository(defaults:defaults)
        let bytes = defaults.data(forKey:"work.v1")!
        try verify(reopened.artifact(next) != nil && reopened.artifact(kept) != nil &&
                   String(decoding:bytes,as:UTF8.self).contains("unrecognized data"),
                   "Saving new work preserves incompatible records for recovery")
        let damaged = Data("unreadable envelope".utf8)
        defaults.set(damaged,forKey:"work.v1")
        let isolated = WorkRepository(defaults:defaults,recoverInterrupted:true)
        let fresh = try isolated.retain(title:"Thread",values:["n":"7"],definition:WorkDefinition(),design:WorkDesign(),goalID:nil)
        try verify(defaults.data(forKey:"work.v1") == damaged && WorkRepository(defaults:defaults).artifact(fresh)?.values["n"] == "7",
                   "A broken envelope remains at its original key and new work survives a second restart")
    }

    private static func verifyEvolution(_ model: AppModel, verify: (Bool,String) throws -> Void) async throws {
        let raw = #"{"source":"field","steps":[{"op":"generate","instruction":"Extract entries","output":{"rows":[{"tag":"string","counts":["integer"],"used":"boolean"}]}}],"label":"Notes","button":"Extract"}"#
        let payload = try JSONSerialization.jsonObject(with: Data(raw.utf8))
        _ = try ToolContract.arguments("present_ui",["title":"Stock","workflow":payload])
        let recipe = try JSONDecoder().decode(ProjectProgram.self,from:Data(raw.utf8))
        try recipe.validate()
        let copy = try JSONDecoder().decode(ProjectProgram.self, from:JSONEncoder().encode(recipe))
        try verify(copy == recipe, "Nested output types survive a saved workflow round trip")
        guard let fields = copy.steps.first?.output else { throw PipelineFailure.execution }
        let tool = ToolSchema.function("return_card_result","Values",fields.mapValues(\.schema),required:fields.keys.sorted())
        func read(_ json: String) throws -> String {
            try CardInference.decode(["tool_calls":[["function":["name":"return_card_result","arguments":json]]]],
                                     tool:tool,language:.english)
        }
        let n = Int.random(in:10...50)
        let result = try read(#"{"rows":[{"tag":"Q","counts":[3,\#(n)],"used":true}]}"#)
        let transform = ProjectProgram(source:.field,steps:[.init(op:.transform, code:"return {state:{text:JSON.parse(input.text).rows.filter(r=>r.used).map(r=>r.tag+','+r.counts.reduce((a,b)=>a+b,0)).join('')}}")],button:"Export",label:"Data",sample:"x",expected:"x",format:"csv")
        let file = try await transform.run(.text(result),model:model)
        try verify(file.filename.hasSuffix(".csv") && file.data == Data("Q,\(n+3)".utf8), "Nested model receipt feeds a local calculation and CSV export")
        for bad in [#"{"rows":[{"tag":"Q","counts":[true],"used":true}]}"#, #"{"rows":[{"tag":"Q","counts":[]}]}"#, #"{"rows":[{"tag":"Q","counts":[],"used":false,"extra":1}]}"#] {
            try verify((try? read(bad)) == nil,"Reject ill-typed, incomplete or undeclared nested model fields")
        }
        let id = UUID()
        defer { model.finishHistoryDeletion([id]) }
        var plan = ProjectProgram(source:.field,steps:[.init(op:.transform,code:"return {state:{text:input.text.toUpperCase()}}")],button:"Convert",label:"Text",sample:"ab",expected:"AB")
        func install() throws {
            var draft: [String:Any] = ["title":"Case","workflow":try JSONSerialization.jsonObject(with:JSONEncoder().encode(plan))]
            try ProjectProgram.expand(&draft,model:model)
            let form = try JSONDecoder().decode(TaskForm.self,from:JSONSerialization.data(withJSONObject:draft["form"]!))
            draft["markup"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(form.markup(processing:true)))
            draft["fields"] = ["input"]
            let surface = try JSONDecoder().decode(TaskSurface.self,from:JSONSerialization.data(withJSONObject:draft))
            try model.commitTaskSurface(surface,id:id,ticket:nil)
        }
        try install()
        await model.performWorkAction(viewID:id,action:"process",fields:["input":"Ab"])?.value
        guard let key = model.work.view(id)?.selected, let saved = model.work.artifact(key)?.workflowOutput else { throw PipelineFailure.execution }
        let url = try model.attachmentURL(saved)
        guard var card = model.sideTasks.first(where: { $0.id == id }), var markup = card.markup else {
            throw PipelineFailure.presentation
        }
        markup.html = "<textarea data-field='input'></textarea><button data-action='process'>↑</button>"
        card.markup = markup
        let nativeHeight = model.cardWindowSize(card).height
        markup.html += "<div data-output='text'></div>"
        card.markup = markup
        let inlineHeight = model.cardWindowSize(card).height
        try verify(nativeHeight - inlineHeight == WorkflowOutput.panelHeight &&
            model.expandedCardState(card)["$output"] == "AB" && card.modelWorkflow == nil,
            "Inline output keeps the actual result and reclaims the entire native panel without an extra toolbar")
        let ai = ProjectProgram(source: .field, steps: [.init(op: .generate, instruction: "Revise")],
                              button: "Apply", label: "Text", history: true)
        card.taskSurface?.actions = [.init(workflow: ai, id: "process", kind: .workflow, compactLabel: "↑")]
        try verify(card.modelWorkflow == ai && card.capsuleAction == nil &&
            model.cardWindowSize(card).height == inlineHeight + WorkflowDisclosure.height,
            "Only an expanded surface with the host data scope can offer the model action")
        let edit = RequestRun(model:model)
        edit.context = TaskRequestContext(input:"Keep input and mark this as a sample",receivedAt:.now,startPolicy:.interfaceFirst,
                                          submittedTaskID:id,owner:.workspace(id))
        try await RequestRun.$current.withValue(edit) {
            let agent = edit.agent
            agent.nativeRequestActive = true
            agent.currentRequest = "Keep input and mark this as a sample"
            agent.activeTaskID = id
            agent.interfaceTicket = model.beginTaskRevision(id,.interface)
            defer { if let ticket = agent.interfaceTicket { model.taskRevisions.finish(ticket) } }
            let proposal: [String:Any] = ["title":"Case","patch":true,"state":["input":"","sample":"yes"]]
            _ = try await agent.executeWorkspaceTool("present_ui",ToolContract.arguments("present_ui",proposal),revision:agent.steeringRevision)
            try verify(model.work.artifact(key)?.values["input"] == "Ab" && model.work.artifact(key)?.values["sample"] == "yes",
                       "A patch cannot overwrite a private workflow input with a generated placeholder")
            let layout = try model.surfaceForView(model.work.view(id)!).markup
            plan.steps[0].code = "return {state:{text:input.text.toLowerCase()}}"
            plan.expected = "ab"
            let update: [String:Any] = ["title":"Case","patch":true,"workflow":try JSONSerialization.jsonObject(with:JSONEncoder().encode(plan))]
            _ = try await agent.executeWorkspaceTool("present_ui",ToolContract.arguments("present_ui",update),revision:agent.steeringRevision)
            let updated = try model.surfaceForView(model.work.view(id)!)
            try verify(updated.markup.html == layout.html && updated.state["input"] == "Ab" && updated.state["sample"] == "yes",
                       "Workflow-only changes preserve the layout, private input and unrelated values")
        }
        let reopened = WorkRepository(defaults:model.preferences)
        try verify(reopened.artifact(key)?.workflowOutput == saved && model.workflowIssue(for:id) != nil &&
            model.workflowOutput(for:id)?.data == Data("AB".utf8), "Changing logic keeps the previous output marked stale across restart")
        await model.performWorkAction(viewID:id,action:"process",fields:["input":" "])?.value
        try verify(model.workflowIssue(for:id) != nil && model.workflowOutput(for:id)?.data == Data("AB".utf8),
                   "Failed input keeps the last verified file readable")
        await model.performWorkAction(viewID:id,action:"process",fields:["input":"Cd"])?.value
        try verify(model.workflowIssue(for:id) == nil && model.workflowOutput(for:id)?.data == Data("cd".utf8) &&
            !FileManager.default.fileExists(atPath:url.path), "Only a successful replacement retires the previous file")
    }
}
#endif
