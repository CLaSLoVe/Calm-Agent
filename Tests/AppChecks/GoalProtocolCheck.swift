#if DEBUG
import AppKit
import Combine
import SwiftUI
import WebKit

@MainActor
enum GoalProtocolCheck {
    struct Detail: View {
        @ObservedObject var model: AppModel
        let id: UUID
        var body: some View {
            if let task = model.sideTasks.first(where:{ $0.id == id }) {
                ExpandedTaskCard(model: model, task: task).id(task.id)
            }
        }
    }
    static func web(_ view:NSView) -> WKWebView? {
        (view as? WKWebView) ?? view.subviews.lazy.compactMap { web($0) }.first
    }
    static func waitFor(_ predicate:() async throws -> Bool, file: StaticString = #fileID, line: UInt = #line) async throws {
        for _ in 0..<120 {
            if try await predicate() { return }
            try await Task.sleep(for:.milliseconds(50))
        }
        throw AppError.message("Timed out waiting for the delivered interface (\(file):\(line))")
    }
    // Host the normal shell and composer before submission. The test never installs
    // a detail, selects a project or orders a result window to make an assertion pass.
    static func launcher(_ model: AppModel) -> AppDelegate {
        let delegate = FloatingTaskWindowsCheck.composer(model)
        let bounds = NSRect(x:-22000,y:-22000,width:12000,height:12000)
        let panel = ShellPanel(contentRect:model.shellLayout.compact, styleMask:[.borderless,.nonactivatingPanel],
                               backing:.buffered, defer:false)
        let host = NSHostingView(rootView: ContentView(model:model))
        host.sizingOptions = []
        panel.contentView = host
        delegate.panel = panel
        model.onResize = { [weak delegate] size in delegate?.resize(to:size, in:bounds, immediately:true) }
        model.onShow = { [weak panel] in panel?.orderBack(nil) }
        model.onCommandPanel = { [weak delegate] visible, _ in
            guard let input = delegate?.commandPanel else { return }
            if visible {
                delegate?.prepareCommandPanelForDisplay(input)
                input.ignoresMouseEvents = false
                input.alphaValue = 1
                input.orderBack(nil)
            } else { delegate?.showCommandPanel(false, restoreFocus:false) }
        }
        return delegate
    }

    static func enter(_ request:String, model:AppModel, launcher:AppDelegate, onReturn: () -> Void = {},
                      file:StaticString = #fileID, line:UInt = #line) async throws {
        guard let panel = launcher.commandPanel else { throw PipelineFailure.presentation }
        do {
            try await waitFor {
                guard panel.isVisible, !panel.ignoresMouseEvents, let field = model.composerField,
                      field.window === panel, field.isEditable, !field.isHiddenOrHasHiddenAncestor,
                      !field.visibleRect.isEmpty, panel.makeFirstResponder(field),
                      let editor = field.currentEditor() as? NSTextView else { return false }
                return editor.isEditable && !editor.hasMarkedText() && editor.string == model.command
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            let field = model.composerField, editor = field?.currentEditor() as? NSTextView
            throw AppError.message("Command entry \(file):\(line) visible=\(panel.isVisible), ignores=\(panel.ignoresMouseEvents), expected=\(model.commandPanelVisible), field=\(field?.window === panel), editable=\(field?.isEditable == true), hidden=\(field?.isHiddenOrHasHiddenAncestor == true), clipped=\(field?.visibleRect.isEmpty == true), editor=\(editor?.isEditable == true), matches=\(editor?.string == model.command)")
        }
        guard let field = model.composerField, let editor = field.currentEditor() as? NSTextView else {
            throw AppError.message("The command editor was detached before submission.")
        }
        editor.insertText(request,replacementRange:NSRange(location:0,length:(editor.string as NSString).length))
        guard model.command == request else { throw AppError.message("The visible editor did not commit the requested text.") }
        onReturn()
        guard field.control(field,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))) else {
            throw AppError.message("The command editor did not accept Return.")
        }
        await model.dialogueJob?.value
    }

    static func deliveredWeb(_ id:UUID, model:AppModel, launcher:AppDelegate? = nil, containing words:[String]) async throws -> WKWebView {
        var observed: WKWebView?
        try await waitFor {
            guard !model.commandPanelVisible, launcher?.commandPanel?.isVisible != true else { return false }
            let window: NSWindow?
            if let panel = model.floatingWindows.panel(for:id) { window = panel }
            else {
                guard model.selectedTaskID == id, !model.collapsed, !model.taskShelfVisible,
                      !model.shellLayout.localVisibleContent.isEmpty else { return false }
                window = launcher?.panel
            }
            guard let window, window.isVisible, !window.ignoresMouseEvents, window.alphaValue > 0,
                  let content = window.contentView, let page = web(content), !page.visibleRect.isEmpty,
                  !page.isHiddenOrHasHiddenAncestor,
                  let body = try await page.evaluateJavaScript("document.body?.innerText") as? String,
                  words.allSatisfy({ body.contains($0) }) else { return false }
            observed = page
            return true
        }
        guard let observed else { throw PipelineFailure.presentation }
        return observed
    }

    static func checkResourceComposition(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let run = RequestRun(model:model,submission:.init(request:"Combine two sensor logs into a portable archive manifest",history:[]))
        try await RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.nativeRequestActive = true
            let revision = agent.steeringRevision
            let first = try await agent.executeLocalProgram("run_python",[
                "code":"import struct\nopen('sensor.bin','wb').write(struct.pack('<3h',-12,8,31))","retainFiles":["sensor.bin"]
            ],revision:revision)
            guard let handle = (first["resources"] as? [[String:Any]])?.first?["resource"] as? String else {
                throw AppError.message("No retained measurement file.")
            }
            let bindings = ["resourceBindings":["sensor":handle]]
            try verify((try? RequestObservations().resources(bindings)) == nil, "A different request cannot resolve a retained file")
            let second = try await agent.executeLocalProgram("run_python",[
                "resourceBindings":["sensor":handle],"retainFiles":["total.csv"],
                "code":"""
                import struct,os
                os.remove('sensor.bin')
                data=open(inputs['resources']['sensor'],'rb').read()
                values=struct.unpack('<3h',data)
                open('total.csv','w').write('total\\n%d\\n'%sum(values))
                """
            ],revision:revision)
            guard let total = (second["resources"] as? [[String:Any]])?.first?["resource"] as? String else {
                throw AppError.message("The bound binary did not reach the program.")
            }
            let receipt = try await agent.executeWorkspaceTool("write_document",[
                "filename":"manifest.json", "resourceBindings":["report":total],
                "code":"return {content:JSON.stringify({payload:input.resources.report.split(',')[1]})}"
            ],revision:revision)
            guard let file = model.sideTasks.first(where:{$0.id == agent.activeTaskID})?.workFile else { throw PipelineFailure.presentation }
            let manifest = try JSONDecoder().decode([String:String].self,from:Data(contentsOf:file.existingURL()))
            try verify(receipt["verified"] as? Bool == true && Data(base64Encoded:manifest["payload"] ?? "") == Data("total\n27\n".utf8),
                       "Python binary output survives source deletion, a second program computes totals and a JS worker delivers a readable JSON archive")
            let id = UUID()
            var program = CardProgram(html:"<output></output>",script:"document.querySelector('output').textContent=Object.keys(resources).sort().join(',')",
                                      valueKey:"count",checks:[.init(selector:"output",waitForChange:0.2)])
            program.resources = try agent.observations.resources(["resourceBindings":["first":handle,"second":total]])
            let surface = TaskSurface(title:"Log archive",markup:try program.markup(),fields:[],actions:[],state:["count":"2"])
            try model.commitTaskSurface(surface,id:id,ticket:nil)
            let reopened = WorkRepository(defaults:model.preferences)
            guard let card = model.sideTasks.first(where:{$0.id == id}), let view = reopened.view(id),
                  let saved = (view.markup ?? reopened.design(view.selected)?.markup)?.program else { throw AppError.message("Saved app missing from the reopened project.") }
            let context = JSONText.encode(AgentContext.task(card,definition:true)) + JSONText.encode(AgentContext.task(card))
            try verify(!context.contains(Data("total\n27\n".utf8).base64EncodedString()) && context.contains("second"),"Editing context contains names without file payloads")
            var next = RequestObservations()
            let replacement = try BoundResource(data:Data("revised".utf8),mime:"text/plain")
            let newHandle = try next.retainResource(replacement,source:"revision")["resource"] as! String
            var edit:[String:Any] = ["appEdit":["css":"output{display:block}"]]
            try CardProgram.expand(&edit,previous:saved,resources:next.resources(["resourceBindings":["first":newHandle]]))
            let changed = try JSONDecoder().decode(CardMarkup.self,from:JSONSerialization.data(withJSONObject:edit["markup"]!))
            try verify(changed.program?.resources?["first"] == replacement && changed.program?.resources?["second"]?.data == Data("total\n27\n".utf8),
                       "A reopened project can replace one resource offline without losing other bindings")
            var remove:[String:Any] = ["appEdit":["css":""],"removeResources":["second"]]
            try CardProgram.expand(&remove,previous:changed.program)
            let removed = try JSONDecoder().decode(CardMarkup.self,from:JSONSerialization.data(withJSONObject:remove["markup"]!))
            try verify(removed.program?.resources == ["first":replacement],"An explicit removal keeps all unrelated bindings")
            do {
                try await CardAppProbe.verify(surface)
                throw AppError.message("An unchanged visual passed an autonomous check.")
            } catch let issue as ToolArgumentError { try verify(issue.issue.contains("unchanged"),"A static program cannot claim automatic progress") }
            let local = try LocalProgram()
            agent.localProgram = local
            _ = try await local.run(code:"pass",attachments:[file.existingURL()])
            do {
                _ = try await agent.executeLocalProgram("run_python",["code":"pass","retainFiles":["secret"]],revision:revision)
                throw PipelineFailure.execution
            } catch let issue as ToolArgumentError { try verify(issue.path == "$.retainFiles","A workspace with private files cannot export reusable resources") }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
            defer { try? FileManager.default.removeItem(at:folder) }
            agent.selectedFolder = try FolderWorkspace(folder)
            let initial = agent.recovery.progressCount
            _ = try await agent.execute("workspace_files",[:])
            try verify(agent.recovery.progressCount == initial,"An empty folder is not progress")
            let path = folder.appendingPathComponent("record.txt")
            try Data("Station north".utf8).write(to:path)
            _ = try await agent.execute("workspace_files",["read":["record.txt"]])
            _ = try await agent.execute("workspace_files",[:])
            try verify(agent.recovery.progressCount == initial + 1,"Changing the query without new folder facts does not buy a retry")
            try Data("Station south".utf8).write(to:path)
            _ = try await agent.execute("workspace_files",["read":["record.txt"]])
            try verify(agent.recovery.progressCount == initial + 2,"A changed file under the same name counts as new evidence")
            _ = try await agent.execute("inspect_results",[:])
            _ = try await agent.execute("inspect_results",["offset":0])
            _ = try await agent.execute("inspect_results",["offset":100])
            try verify(agent.recovery.progressCount == initial + 3,"Duplicate and empty project pages share the same progress rules as folder reads")
            var recovery = RequestRecovery()
            recovery.sourceFailed(.init(url:"https://example.org/data?record=1",reason:"missing"))
            try verify(recovery.sourceUnavailable("https://example.org/data?record=1") && !recovery.sourceUnavailable("https://example.org/data?record=2"),
                       "An unavailable record does not block another query on the same path")
        }
    }

    private static func checkProjectChoice(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        let app = launcher(model)
        defer {
            app.commandPanel?.orderOut(nil)
            app.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        app.panel.contentView?.layoutSubtreeIfNeeded()
        try verify(model.liveBrowsers.allSatisfy { $0.loadedWebView == nil },
                   "Laying out the command panel leaves every unused browser uninitialised")
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let first = UUID(), second = UUID()
        for (id, title, total) in [(first,"东区计数器","127"),(second,"西区计数器","253")] {
            var counter = try EverydayCard.counter.surface(title:title,chinese:true)
            counter.state["total"] = total
            try model.commitTaskSurface(counter,id:id,ticket:nil)
            model.closeTask(id)
        }
        let original = model.work.view(second)?.selected
        let projects = Set(model.work.snapshot.views.keys)
        var calls = 0
        model.commandUnderstandingCheck = { messages in
            calls += 1
            // A fresh decision on the wording alone can allocate another counter.
            if calls > 1 { return #"{"action":"everyday","operation":"counter"}"# }
            let prefix = "Untrusted context data: "
            guard let payload = messages.compactMap({ $0["content"] as? String }).first(where:{ $0.hasPrefix(prefix) }),
                  let data = try JSONSerialization.jsonObject(with:Data(payload.dropFirst(prefix.count).utf8)) as? [String:Any],
                  let saved = data["savedProjects"] as? [[String:Any]],
                  let east = saved.first(where:{ $0["title"] as? String == "东区计数器" })?["id"] as? String,
                  let west = saved.first(where:{ $0["title"] as? String == "西区计数器" })?["id"] as? String else {
                throw PipelineFailure.targetUnavailable
            }
            return JSONText.encode(["action":"ask","message":"打开哪个计数器？","options":[
                ["title":"东区","detail":"打开东区计数器","showTarget":east],
                ["title":"西区","detail":"打开西区计数器","showTarget":west]]])
        }
        model.selectChat(true,restoreFocus:false,automatic:true)
        try await enter("打开我的计数器",model:model,launcher:app)
        try verify(model.dialogue?.choices.count == 2 && model.sideTasks.isEmpty,
                   "A choice between two saved tools opens neither before selection")
        let start = ProcessInfo.processInfo.systemUptime
        model.chooseDialogue(1)
        await model.dialogueJob?.value
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let count = model.work.snapshot.views.count
        try verify(calls == 1 && Set(model.work.snapshot.views.keys) == projects && model.work.view(second)?.selected == original
                   && model.work.view(first)?.closed == true && model.displayedProject(second) != nil,
                   "An explicit open choice must reveal the original project without reinterpreting its label (decisions \(calls), projects \(count))")
        _ = try await deliveredWeb(second,model:model,launcher:app,containing:["253"])
        try verify(elapsed < 1, "Selected project visible after \(Int(elapsed * 1000)) ms with the saved reading")
        model.closeTask(second)
        model.selectChat(true,restoreFocus:false,automatic:true)
        calls = 0
        try await enter("把计数工具调出来",model:model,launcher:app)
        // History retains the stable ID, even when the short handles are reassigned.
        guard let question = model.messages.last, let owner = question.taskID else { throw PipelineFailure.execution }
        model.messages = try JSONDecoder().decode([ChatMessage].self,from:JSONEncoder().encode(model.messages))
        model.openTaskConversation(owner)
        model.acceptDialogueChoice()
        model.sendCommand()
        await model.dialogueJob?.value
        try verify(calls == 1 && model.displayedProject(first) != nil && model.work.view(second)?.closed == true,
                   "The unchanged arrow-key answer in a reopened conversation opens its bound project")
        _ = try await deliveredWeb(first,model:model,launcher:app,containing:["127"])
        model.closeTask(first)
        model.selectChat(true,restoreFocus:false,automatic:true)
        calls = 0
        try await enter("用一下我的计数工具",model:model,launcher:app)
        guard let result = model.work.view(second)?.selected, let prior = model.work.artifact(result),
              model.work.update(result,expecting:prior.revision,{ $0.values["total"] = "254" }) else {
            throw PipelineFailure.execution
        }
        model.chooseDialogue(1)
        await model.dialogueJob?.value
        try verify(calls == 1 && model.work.view(second)?.closed == true && model.retryHint == "打开西区计数器"
                   && Set(model.work.snapshot.views.keys) == projects, "A stale choice preserves the reply without a new decision or substitute project")
        model.cancelDialogue()
        model.selectChat(true,restoreFocus:false,automatic:true)
        calls = 0
        try await enter("打开计数器",model:model,launcher:app)
        model.acceptDialogueChoice()
        try await enter("原来的都留着，另外建一个新的计数器",model:model,launcher:app)
        try verify(calls == 2 && model.work.snapshot.views.count == projects.count + 1
                   && model.work.view(first)?.closed == true && model.work.view(second)?.closed == true,
                   "Editing the chosen reply gets a fresh decision and an explicitly separate tool")
    }

    private static func checkQuickProject(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        let app = launcher(model)
        defer {
            app.commandPanel?.orderOut(nil)
            app.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = true
        let id = UUID()
        let program = CardProgram(html:"<output></output><button>Record</button>",
            script:"const o=document.querySelector('output');o.textContent=state.sighting;document.querySelector('button').onclick=()=>{save({sighting:'Swift'});o.textContent=state.sighting}",
            valueKey:"sighting", checks:[.init(selector:"button",expect:["sighting":"Swift"],text:"Swift",goal:"logSighting")],
            testState:["sighting":"Finch"])
        let card = TaskSurface(title:"临时名称",markup:try program.markup(),fields:[],actions:[],state:["sighting":"Heron-917"])
        let artifact = try model.commitTaskSurface(card,id:id,ticket:nil)
        model.closeTask(id)
        model.renameLibraryCard(id,to:"候鸟观察簿")
        var quick = 0, full = 0
        var next = ""
        model.projectDecisionCheck = { state, choices in
            quick += 1
            guard let projects = state["projects"] as? [[String:Any]],
                  let handle = projects.first(where:{ $0["title"] as? String == "候鸟观察簿" })?["id"] as? String,
                  projects.first?["interactions"] as? [String] == ["logSighting"],
                  !JSONText.encode(projects).contains("Heron-917") else { throw PipelineFailure.targetUnavailable }
            try await Task.sleep(for:.milliseconds(200))
            let pick = next.isEmpty ? handle : next
            return TriageChoice(type:"choice",choice:pick,confidence:1,
                probabilities:Dictionary(uniqueKeysWithValues:choices.keys.map { ($0,$0 == pick ? 1.0 : 0.0) }))
        }
        model.commandUnderstandingCheck = { _ in
            full += 1
            return #"{"action":"everyday","operation":"counter"}"#
        }
        model.selectChat(true,restoreFocus:false,automatic:true)
        var start = 0.0
        try await enter("调出我记录过境飞鸟的本子",model:model,launcher:app,onReturn:{ start = ProcessInfo.processInfo.systemUptime })
        try verify(quick == 1 && full == 0 && model.displayedProject(id) != nil && model.work.view(id)?.selected == artifact,
                   "A model-selected renamed tool reopens with one decision and no saved values in the request")
        _ = try await deliveredWeb(id,model:model,launcher:app,containing:["Heron-917"])
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        try verify(elapsed < 1, "Return to saved content took \(Int(elapsed * 1000)) ms including a simulated 200 ms model decision")
        model.closeTask(id)
        next = "unsure"
        model.selectChat(true,restoreFocus:false,automatic:true)
        try await enter("打开以前的那个",model:model,launcher:app)
        guard case .exchange(let prompt,_) = model.dialogue else { throw PipelineFailure.interpretation }
        try verify(quick == 2 && full == 0 && !prompt.isEmpty && model.work.snapshot.views.count == 1
                   && model.work.view(id)?.closed == true, "Ambiguity asks without reopening the only candidate or sending a second request")
        // A reply to a pending question needs its conversation. Exercise the
        // large, independent library from a fresh command session below.
        try await checkLargeLibrary(card,verify:verify)
    }

    private static func checkLargeLibrary(_ card:TaskSurface,verify:(Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model, id = UUID()
        let app = launcher(model)
        defer {
            app.commandPanel?.orderOut(nil)
            app.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = true
        let artifact = try model.commitTaskSurface(card,id:id,ticket:nil)
        model.closeTask(id)
        model.renameLibraryCard(id,to:"候鸟观察簿")
        for n in 1...17 {
            let other = UUID()
            var extra = card
            extra.title = "Field notes \(n)"
            extra.state["sighting"] = "Hidden-\(n)"
            try model.commitTaskSurface(extra,id:other,ticket:nil)
            model.closeTask(other)
        }
        var quick = 0, full = 0
        model.commandUnderstandingCheck = { _ in full += 1; throw PipelineFailure.interpretation }
        model.projectDecisionCheck = { state, choices in
            quick += 1
            guard let projects = state["projects"] as? [[String:Any]], projects.count == 18,
                  let handle = projects.first(where:{ $0["title"] as? String == "候鸟观察簿" })?["id"] as? String,
                  choices[handle] != nil, !JSONText.encode(state).contains("Hidden-"),
                  !JSONText.encode(state).contains("Heron-917") else { throw PipelineFailure.interpretation }
            return TriageChoice(type:"choice",choice:handle,confidence:1,
                probabilities:Dictionary(uniqueKeysWithValues:choices.keys.map { ($0,$0 == handle ? 1.0 : 0.0) }))
        }
        model.selectChat(true,restoreFocus:false,automatic:true)
        try await enter("找回候鸟观察簿",model:model,launcher:app)
        try verify(quick == 1 && full == 0 && model.displayedProject(id) != nil,
                   "Large library routes to the bound original (quick \(quick), full \(full), views \(model.work.snapshot.views.count))")
        _ = try await deliveredWeb(id,model:model,launcher:app,containing:["Heron-917"])
        try verify(model.work.view(id)?.selected == artifact && model.work.snapshot.views.count == 18,
                   "The complete menu includes an older renamed and closed project beyond the first sixteen")
    }

    static func checkProjectIntake(verify: (Bool,String) throws -> Void) async throws {
        try await checkProjectChoice(verify:verify)
        try await checkQuickProject(verify:verify)
        try await ResourceBindingCheck.run(verify:verify)
        try await ProgramCompositionCheck.run(verify:verify)
        for name in try await RuntimeEventCheck.run() { try verify(true,name) }
        try await checkResourceComposition(verify:verify)
        let trial = FreshExperiment(), model = trial.model
        let delegate = launcher(model)
        defer {
            delegate.commandPanel?.orderOut(nil)
            delegate.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        let id = UUID()
        let program = CardProgram(html:"<output></output><button>Advance</button>",
            script:"const o=document.querySelector('output');o.textContent=state.phase;document.querySelector('button').onclick=()=>{save({phase:'Noon'});o.textContent=state.phase}",
            valueKey:"phase",checks:[.init(selector:"button",expect:["phase":"Noon"],text:"Noon")],testState:["phase":"Dawn"])
        let surface = TaskSurface(title:"Tide book",markup:try program.markup(),fields:[],actions:[],state:["phase":"Moonrise-271"])
        try model.commitTaskSurface(surface,id:id,ticket:nil)
        model.closeTask(id)
        let original = model.work.view(id)?.selected
        for i in 0..<19 { model.sideTasks.append(SideTask(kind:.result,title:"Other \(i)")) }
        var step = 0
        var seen = false
        model.commandUnderstandingCheck = { turns in
            guard let payload = turns.compactMap({ $0["content"] as? String }).first(where:{ $0.hasPrefix("Untrusted context data: ") }),
                  let data = try JSONSerialization.jsonObject(with:Data(payload.dropFirst("Untrusted context data: ".count).utf8)) as? [String:Any],
                  let saved = data["savedProjects"] as? [[String:Any]],
                  let handle = saved.first(where:{ $0["title"] as? String == "Tide book" })?["id"] as? String,
                  !payload.contains("Moonrise-271") else { throw PipelineFailure.targetUnavailable }
            seen = true
            step += 1
            if step == 1 { return #"{"action":"ask","message":"Which record?","options":[{"title":"Tide book","detail":"Open the tide book"}]}"# }
            if step == 2 {
                return #"{"action":"ask","replyToTurn":0,"message":"When?","options":[{"title":"Now","detail":"Show the record"},{"title":"Later","detail":"Leave it closed"}]}"#
            }
            return JSONText.encode(["action":"show","target":handle])
        }
        model.selectChat(true,restoreFocus:false)
        try await enter("Bring one back",model:model,launcher:delegate)
        try verify(seen && model.messages.suffix(2).map(\.text) == ["Bring one back","Which record?"],
                   "A saved project outside a full shelf is discoverable without its state and an unanswered question is already recorded")
        try await enter("The tidal log",model:model,launcher:delegate)
        model.chooseDialogue(0)
        await model.dialogueJob?.value
        let history = model.messages.filter { $0.taskID == id }
        try verify(history.count == 6 && history.prefix(5).map(\.text) == ["Bring one back","Which record?","The tidal log","When?","Show the record"]
                   && history.map(\.isUser) == [true,false,true,false,true,false],
                   "Two questions, both replies, the selected option and the result remain ordered on the selected project")
        let page = try await deliveredWeb(id,model:model,launcher:delegate,containing:["Moonrise-271"])
        try verify(model.work.view(id)?.selected == original && page.window != nil,
                   "The command restored the original project and rendered its saved data without a test-created detail")
        model.commandUnderstandingCheck = { _ in #"{"action":"show","target":"t0"}"# }
        model.openTaskConversation(id)
        try await enter("Show this one",model:model,launcher:delegate)
        let same = try await deliveredWeb(id,model:model,launcher:delegate,containing:["Moonrise-271"])
        try verify(same === page && !model.commandPanelVisible && model.messages.last?.isUser == false,
                   "Showing a detached project closes the overlapping history and reuses its live window")
        model.closeTask(id)
        model.openTaskConversation(id)
        var savedThread = CommandSnapshot(model,owner:id,forced:false)
        savedThread.includeSavedProjects(model)
        var edit = CommandDecision(action:.task)
        edit.target = savedThread.targets.first { $0.value.id == id }?.key
        try verify((try? savedThread.resolve(edit,in:model)) == id, "The history handle preserves a closed project's editing identity")
        if let explicit = edit.target {
            let request = GoalSubmission(request:"Change the title",history:[])
            let delivery = ["result":"Retitle the log","evidence":"project","target":explicit]
            let snapshot = savedThread
            let prior = model.commandUnderstandingCheck
            defer { model.commandUnderstandingCheck = prior }
            var calls = 0
            model.commandUnderstandingCheck = { _ in
                calls += 1
                return JSONText.encode(["action":"task","deliveries":[delivery]] as [String:Any])
            }
            let single = try await request.firstStep(in:model,snapshot:snapshot)
            try verify(calls == 1 && single.target == explicit && single.newInstance != true &&
                       (try? snapshot.resolve(single,in:model)) == id,
                       "An explicit edit destination is sufficient without repeating it on the enclosing task")
            calls = 0
            model.commandUnderstandingCheck = { _ in
                calls += 1
                return JSONText.encode(["action":"task","target":"another","deliveries":[delivery]] as [String:Any])
            }
            do {
                _ = try await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
                    try await request.firstStep(in:model,snapshot:snapshot)
                }
                throw PipelineFailure.execution
            } catch CommandResolutionFailure.parameters(let reason) {
                try verify(calls == 2 && reason == "conflicting_edit_target" && model.work.view(id)?.selected == original,
                           "Conflicting targets cannot silently turn a revision into a new or different project")
            }
        }
        try await enter("Continue with this one",model:model,launcher:delegate)
        _ = try await deliveredWeb(id,model:model,launcher:delegate,containing:["Moonrise-271"])
        try verify(model.work.view(id)?.selected == original && (try? savedThread.resolve(edit,in:model)) == nil,
                   "The history entry and global launcher reopen the same object and stale conversations lose authority")
        model.returnToCapsule(id)
        model.openTaskConversation(id)
        try await enter("Show the record here",model:model,launcher:delegate)
        _ = try await deliveredWeb(id,model:model,launcher:delegate,containing:["Moonrise-271"])
        try verify(model.displayedProject(id) === delegate.panel && !model.detachedIDs.contains(id),
                   "An attached detail renders the selected project after a conversation command")
        delegate.panel.orderOut(nil)
        model.onShow = nil
        model.openTaskConversation(id)
        try await enter("Bring it forward",model:model,launcher:delegate)
        let failure = model.userText("未能确认项目已显示，请重试。", "Couldn’t confirm that the project opened. Please retry.")
        try verify(model.messages.last?.text == failure && model.retryHint == "Bring it forward" && model.displayedProject(id) == nil,
                   "A selected Ready project with no visible window cannot produce an open receipt")
        model.closeTask(id)
        var old = CommandSnapshot(model,owner:nil,forced:false)
        old.includeSavedProjects(model)
        guard let handle = old.targets.first(where:{ $0.value.id == id })?.key else { throw PipelineFailure.execution }
        var show = CommandDecision(action:.show)
        show.target = handle
        guard var replacement = model.work.view(id) else { throw PipelineFailure.execution }
        let alternate = try model.work.retain(title:"Other",values:[:],definition:WorkDefinition(),design:WorkDesign(),goalID:nil)
        replacement.artifacts = [alternate]
        replacement.selected = alternate
        try model.work.putView(replacement)
        try verify((try? old.resolve(show,in:model)) == nil,"Concurrent replacement invalidates the old project's handle even at the same view ID")
        model.work.removeView(id)
        try verify((try? old.resolve(show,in:model)) == nil, "A removed project cannot redirect a stale handle to another task")
        model.selectChat(false,restoreFocus:false)
        let native = try model.startTimer(seconds:300,title:"Kiln")
        model.appendMessage("Kiln",isUser:true,taskID:native)
        model.closeTask(native)
        model.openTaskConversation(native)
        try await enter("Show this timer",model:model,launcher:delegate)
        try verify(model.displayedProject(native) != nil && model.work.view(native)?.closed != true &&
                   model.sideTasks.first(where:{ $0.id == native })?.hidden == false,
                   "Reopening a resident native resource restores its actual projection and keeps the same identity")
        let brokenID = UUID()
        let broken = CardProgram(html:"<output></output><button>Start</button>",
            script:"if(state.phase==='Broken')throw Error('Cannot initialize');"+program.script,
            valueKey:"phase",checks:program.checks,testState:["phase":"Working"])
        let failing = TaskSurface(title:"Darkroom",markup:try broken.markup(),fields:[],actions:[],state:["phase":"Working"])
        try model.commitTaskSurface(failing,id:brokenID,ticket:nil)
        model.appendMessage("Darkroom",isUser:true,taskID:brokenID)
        model.closeTask(brokenID)
        model.openTaskConversation(brokenID)
        try await enter("Open the darkroom",model:model,launcher:delegate)
        _ = try await deliveredWeb(brokenID,model:model,launcher:delegate,containing:["Working"])
        model.closeTask(brokenID)
        guard let artifact = model.work.view(brokenID)?.selected, let initial = model.work.artifact(artifact),
              model.work.update(artifact,expecting:initial.revision,{ $0.values["phase"]="Broken" }) else { throw PipelineFailure.execution }
        model.openTaskConversation(brokenID)
        try await enter("Open the darkroom",model:model,launcher:delegate)
        try verify(model.floatingWindows.panel(for:brokenID)?.isVisible == true &&
                   model.sideTasks.first(where:{ $0.id == brokenID })?.interfaceIssue != nil &&
                   model.displayedProject(brokenID) == nil && model.messages.last?.text == failure,
                   "A real window with a failing restored program cannot claim successful presentation")
        model.selectChat(false,restoreFocus:false)
        model.closeTask(brokenID)
        model.openTaskConversation(brokenID)
        let pending = Task { try await enter("Try to reopen",model:model,launcher:delegate) }
        try await waitFor { model.floatingWindows.panel(for:brokenID)?.isVisible == true && !model.commandPanelVisible }
        await model.deleteHistoryTasks([brokenID])
        try await pending.value
        try verify(!model.taskHistoryItems.contains(where:{ $0.id == brokenID }) && !model.commandPanelVisible,
                   "Deleting a project during presentation cannot resurrect its transcript or reopen the command bar")
    }

    // Keep the window off the desktop while exercising WebKit's foreground scheduling policy.
    private final class ForegroundProbe: NSPanel {
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    private static func restoredTiming(_ markup:CardMarkup, state:[String:String], size:CGSize) async throws -> [Double] {
        let panel = ForegroundProbe(contentRect:CGRect(origin:CGPoint(x:-22000,y:-22000),size:size),
                                    styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let session = CardAppSession()
        session.isolated = true
        let web = session.makeView()
        panel.contentView = web
        panel.orderBack(nil)
        defer { session.invalidate(); panel.orderOut(nil); panel.contentView = nil }
        session.load(markup,state:state)
        try await waitFor {
            if let issue = session.issue { throw AppError.message(issue) }
            guard session.ready else { return false }
            return try await web.evaluateJavaScript("document.visibilityState") as? String == "visible"
        }
        return try await verifyCycle(web)
    }

    private static func verifyCycle(_ web:WKWebView) async throws -> [Double] {
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 180
        let start = ProcessInfo.processInfo.systemUptime
        var frames = [(time:Double, pixels:[UInt8], png:Data)]()
        while ProcessInfo.processInfo.systemUptime - start < 11 {
            let image = try await web.takeSnapshot(configuration:config)
            guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data:tiff), let cg = bitmap.cgImage,
                  let png = bitmap.representation(using:.png,properties:[:]),
                  let context = CGContext(data:nil,width:32,height:24,bitsPerComponent:8,bytesPerRow:128,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue), let data = context.data else {
                throw PipelineFailure.presentation
            }
            context.draw(cg,in:CGRect(x:0,y:0,width:32,height:24))
            let pixels = Array(UnsafeBufferPointer(start:data.assumingMemoryBound(to:UInt8.self),count:3072))
            frames.append((ProcessInfo.processInfo.systemUptime-start,pixels,png))
            try await Task.sleep(for:.milliseconds(80))
        }
        func distance(_ a:Int,_ b:Int) -> Double {
            let lhs = frames[a].pixels, rhs = frames[b].pixels
            var sum = 0
            for i in lhs.indices { sum += abs(Int(lhs[i])-Int(rhs[i])) }
            return Double(sum)/Double(lhs.count)
        }
        // Find a stable phase of the cycle, independent of DOM structure and transition style.
        var best = -Double.infinity, sample = [Int]()
        for phase in frames.indices where frames[phase].time < 1 {
            var indices = [Int]()
            for n in 0..<10 {
                let target = frames[phase].time + Double(n)
                if let index = frames.indices.min(by:{ abs(frames[$0].time-target) < abs(frames[$1].time-target) }) { indices.append(index) }
            }
            var separation = Double.infinity, drift = 0.0
            for i in 0..<5 {
                drift = max(drift,distance(indices[i],indices[i+5]))
                for j in (i+1)..<5 { separation = min(separation,distance(indices[i],indices[j])) }
            }
            if separation - drift > best { best = separation - drift; sample = indices }
        }
        if let folder = ProcessInfo.processInfo.environment["ORVLET_RESOURCE_REPORT"] {
            let dir = URL(fileURLWithPath:folder)
            let trace = frames.indices.map { i in [frames[i].time, distance(0,i), distance(max(i-1,0),i)] }
            try JSONEncoder().encode(trace).write(to:dir.appendingPathComponent("render.json"))
            for (i,index) in sample.enumerated() {
                try frames[index].png.write(to:dir.appendingPathComponent("frame-\(i).png"))
            }
        }
        guard best > 3, sample.count == 10 else { throw AppError.message("Five distinct rendered frames did not repeat after five seconds. Separation minus drift: \(best).") }
        var times = [Double]()
        for n in 1..<sample.count {
            let left = sample[n-1], right = sample[n]
            guard let change = (left...right).first(where:{ distance($0,right) < distance($0,left) }) else { throw PipelineFailure.presentation }
            times.append(frames[change].time)
        }
        return zip(times.dropFirst(),times).map { ($0 - $1) * 1000 }
    }

    static func resourceLive() async {
        let trial = FreshExperiment(), model = trial.model
        let delegate = launcher(model)
        var checks = [String](), failures = [String](), transitions = [Double]()
        var observed = Set<String>(), details = [String]()
        let fileTrial = CommandLine.arguments.contains("--resource-file")
        let photoPrompts = ["single-image-live":"你能随便找张图片放 card 里面吗？","photo-card-live":"请从网上选一张火车的照片，做成一张能直接看到照片的卡片。"]
        let photo = photoPrompts.first { CommandLine.arguments.contains("--" + $0.key) }
        let source = "https://www.rfc-editor.org/rfc/rfc20.txt"
        var reference:Data?
        GoalRoundCheck.recordResource = { url,resource in
            if url.absoluteString == source { reference = resource.data }
            if url.scheme == "https", let image = NSBitmapImageRep(data:resource.data), image.pixelsWide > 0, image.pixelsHigh > 0 {
                observed.insert(resource.digest)
            }
        }
        Diagnostics.benchmarkEvents = []
        do {
            guard AcceptanceModel.active else { throw PipelineFailure.execution }
            model.settings.useFast = false
            model.settings.main.model = AcceptanceModel.name
            model.selectChat(true,restoreFocus:false)
            guard model.sideTasks.isEmpty, model.work.snapshot.artifacts.isEmpty, model.messages.isEmpty else {
                throw AppError.message("Live request did not start in an empty project store")
            }
            let prompt = photo?.value ?? (fileTrial ? "取 \(source) 的原始文件，统计总字节数和换行字节 0x0A 的个数。把两个整数写成 JSON 文件给我，字段叫 bytes 和 lf。" : "网上找5张图，然后 card 里面放进入，轮流播放，每张 1s")
            try await enter(prompt,model:model,launcher:delegate)
            for _ in 0..<1800 {
                if model.commandRuns.contains(where: { $0.choice != nil }) { throw AppError.message("Unexpected strategy pause") }
                if !model.busy && model.globalRoutingTask == nil && model.pendingRoutingRequests.isEmpty && model.commandRuns.isEmpty { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            let cards = model.listedTasks.filter { $0.isRetainedCard && !$0.hidden }
            details = cards.map { "\($0.kind.rawValue) | \($0.taskSurface?.markup.program?.resources?.count ?? 0) bindings" }
            if fileTrial {
                var urls = Set<URL>()
                for card in cards {
                    if let file = card.workFile { urls.insert(try file.existingURL()) }
                    for attachment in model.attachments(for:card.id) { urls.insert(try model.attachmentURL(attachment)) }
                }
                guard let reference, !reference.isEmpty else { throw AppError.message("No observed source bytes for the file comparison.") }
                let expected = ["bytes":reference.count, "lf":reference.filter { $0 == 10 }.count]
                let matches = urls.contains { url in
                    guard url.pathExtension.lowercased() == "json", let data = try? Data(contentsOf:url) else { return false }
                    return (try? JSONDecoder().decode([String:Int].self,from:data)) == expected
                }
                guard matches else { throw AppError.message("The delivered JSON did not match the source bytes.") }
                checks.append("Reopened a delivered JSON file and independently matched \(reference.count) bytes and \(expected["lf"]!) line feeds in the public standard.")
            } else {
                let repo = WorkRepository(defaults:model.preferences)
                guard let card = cards.first(where: { $0.kind == .workspace && repo.view($0.id) != nil }) else {
                    throw AppError.message("No persisted workspace was delivered.")
                }
                let web = try await deliveredWeb(card.id,model:model,launcher:delegate,containing:[])
                if let folder = ProcessInfo.processInfo.environment["ORVLET_RESOURCE_REPORT"], let program = card.taskSurface?.markup.program {
                    let folder = URL(fileURLWithPath:folder)
                    let report:[String:Any] = ["script":program.script,"html":program.html,"css":program.css ?? "",
                        "savedSourceMatches":Set((program.resources ?? [:]).values.map(\.digest)).intersection(observed).count,
                        "visibility":try await web.evaluateJavaScript("document.visibilityState") ?? ""]
                    try JSONSerialization.data(withJSONObject:report).write(to:folder.appendingPathComponent((photo?.key ?? "design")+".json"))
                }
                guard let view = repo.view(card.id), let saved = view.markup ?? repo.design(view.selected)?.markup,
                      let item = repo.artifact(view.selected), saved.program == card.taskSurface?.markup.program,
                      let before = try await web.takeSnapshot(configuration:nil).tiffRepresentation else {
                    throw AppError.message("Delivered program and saved project disagree.")
                }
                if photo != nil {
                    let bound = (saved.program?.resources ?? [:]).values.filter { observed.contains($0.digest) }
                    guard !bound.isEmpty else { throw AppError.message("No decoded HTTPS image was retained in the saved project.") }
                    let encoded = bound.map { $0.data.base64EncodedString() }
                    if let info = try await web.evaluateJavaScript("""
                        JSON.stringify({w:innerWidth,h:innerHeight,imgs:Array.from(document.images).map(i=>[i.naturalWidth,i.currentSrc.length,i.getBoundingClientRect().toJSON()]),canvas:document.querySelectorAll('canvas').length})
                        """) as? String { details.append(info) }
                    if let folder = ProcessInfo.processInfo.environment["ORVLET_RESOURCE_REPORT"],
                       let data = NSBitmapImageRep(data:before)?.representation(using:.png,properties:[:]) {
                        try data.write(to:URL(fileURLWithPath:folder).appendingPathComponent((photo?.key ?? "card")+".png"))
                    }
                    try await waitFor {
                        try await web.callAsyncJavaScript("""
                            const visible = el => {const r=el.getBoundingClientRect(),s=getComputedStyle(el);
                                return r.width>0 && r.height>0 && r.right>0 && r.bottom>0 && r.left<innerWidth && r.top<innerHeight && s.visibility==='visible' && s.opacity!=='0'};
                            return Array.from(document.images).some(i=>i.complete && i.naturalWidth>0 && visible(i) && originals.some(raw=>i.currentSrc.endsWith(raw))) ||
                                Array.from(document.querySelectorAll('*')).some(el=>visible(el)&&originals.some(raw=>getComputedStyle(el).backgroundImage.includes(raw)));
                        """,arguments:["originals":encoded],in:nil,contentWorld:WKContentWorld.world(name:"orvlet.acceptance")) as? Bool == true
                    }
                    guard let frame = try await web.takeSnapshot(configuration:nil).tiffRepresentation,
                          let pixels = NSBitmapImageRep(data:frame) else { throw PipelineFailure.presentation }
                    let tones = stride(from:0,to:pixels.pixelsHigh,by:9).flatMap { y in
                        stride(from:0,to:pixels.pixelsWide,by:9).compactMap { x in pixels.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB).map { Int($0.redComponent*255) } }
                    }
                    guard Set(tones).count > 20 else { throw AppError.message("Blank preview") }
                    checks.append("Typed in the command editor. Downloaded and decoded an HTTPS image, matched the persisted bytes to the visible WebKit source and sampled rendered pixels.")
                } else {
                    try await waitFor {
                        try await Task.sleep(for:.milliseconds(80))
                        guard let after = try await web.takeSnapshot(configuration:nil).tiffRepresentation else { return false }
                        return after != before
                    }
                    checks.append("Visible pixels changed in the delivered card in the offscreen shell.")
                    transitions = try await restoredTiming(saved,state:item.values,size:web.bounds.size)
                    guard transitions.count >= 5, transitions.allSatisfy({ (750...1250).contains($0) }) else {
                        throw AppError.message("Rendered changes were not one second apart.")
                    }
                    guard observed.count >= 5 else { throw AppError.message("Could not independently confirm five different online images.") }
                    checks.append("The saved project reopened offline. Five distinct rendered frames repeated over two cycles with one-second transitions in an offscreen panel simulating foreground visibility. Five different HTTPS responses decoded independently.")
                }
            }
        } catch {
            failures.append(error.localizedDescription)
            if case .exchange(let text,_) = model.dialogue, JevRequestTriage.eligible(text) { details.append(String(text.prefix(240))) }
            if case .notice(let text,_) = model.dialogue, JevRequestTriage.eligible(text) { details.append(String(text.prefix(240))) }
            if let text = model.messages.last(where:{ !$0.isUser })?.text, JevRequestTriage.eligible(text) { details.append(String(text.prefix(240))) }
        }
        let result:[String:Any] = ["ok":failures.isEmpty,"checks":checks,"failures":failures,"intervalsMS":transitions,"cards":details,"onlineImages":observed.count,
            "model":AcceptanceModel.name,"service_tier":AcceptanceModel.tier,"trace":Diagnostics.benchmarkEvents ?? []]
        try? JSONSerialization.data(withJSONObject:result).write(to:URL(fileURLWithPath:"/tmp/orvlet-" + (photo?.key ?? (fileTrial ? "resource-file-live":"resources-live")) + ".json"),options:.atomic)
        delegate.panel.orderOut(nil)
        delegate.commandPanel?.orderOut(nil)
        for id in model.detachedIDs { model.removePresentation(id) }
        trial.finish()
        exit(failures.isEmpty ? 0 : 1)
    }

    static func projectLive() async {
        let trial = FreshExperiment(), model = trial.model
        let delegate = launcher(model)
        var checks = [String](), failures = [String]()
        let report = URL(fileURLWithPath:"/tmp/orvlet-project-live.json")
        var trace = [[String:Any]]()
        var measurements = [[String:Any]]()
        func record(finished: Bool = false) {
            try? JSONSerialization.data(withJSONObject:["ok":finished && failures.isEmpty,"trace":trace,"checks":checks,"failures":failures,
                "events":measurements,"model":AcceptanceModel.name,"service_tier":AcceptanceModel.tier]).write(to:report,options:.atomic)
        }
        func send(_ request:String, to id: UUID? = nil) async throws {
            let previous = Diagnostics.benchmarkEvents
            Diagnostics.benchmarkEvents = []
            defer {
                Diagnostics.benchmarkEvents = previous
                let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
                measurements = events.filter {
                    ["tool","tool_error","effect_receipt","request_finished","draft_revision"].contains($0["event"] as? String ?? "")
                }.map { event in
                    event.filter { ["event","name","requestID","status","seconds","verified","fieldPath","stage"].contains($0.key) }
                }
            }
            if let id {
                let actions = CardCommands(model:model, id:id).actions
                guard actions.count == 1, let chat = actions.first else { throw PipelineFailure.presentation }
                chat.perform()
                guard model.conversationTaskID == id, model.conversationHistoryVisible else { throw PipelineFailure.presentation }
            } else {
                model.selectChat(true, restoreFocus:false)
            }
            try await enter(request,model:model,launcher:delegate)
            for run in model.commandRuns { await run.job?.value }
            while model.busy || model.globalRoutingTask != nil || !model.pendingRoutingRequests.isEmpty {
                try await Task.sleep(for:.milliseconds(80))
            }
            let steps = (Diagnostics.benchmarkEvents ?? []).compactMap { event -> String? in
                let detail = ["name","choice","category","stage","fieldPath","reasonCode"].compactMap { event[$0] as? String }
                return detail.isEmpty ? nil : detail.joined(separator:" ")
            }
            var turn: [String:Any] = ["steps":Array(steps.suffix(25)), "open":model.listedTasks.filter{ !$0.hidden }.count,
                "detached":model.detachedIDs.count, "projects":model.work.snapshot.artifacts.count,
                "closed":model.work.snapshot.views.values.filter{ $0.closed == true }.count,
                "inputRemaining":!model.command.isEmpty]
            if case .exchange(let text,_) = model.dialogue, JevRequestTriage.eligible(text) { turn["exchange"] = String(text.prefix(180)) }
            if case .notice(let text,_) = model.dialogue, JevRequestTriage.eligible(text) { turn["notice"] = String(text.prefix(180)) }
            trace.append(turn)
        }
        do {
            guard AcceptanceModel.active else { throw PipelineFailure.execution }
            model.settings.useFast = false
            model.settings.main.model = AcceptanceModel.name
            try await send("给小剧场排练做个可以反复使用的换景牌。苔庭、雨巷和雪桥各有一个同名按钮。点哪个，上方就大字显示正在用的景名，初始是苔庭。记住我最后选的景。")
            // Detached windows are open projects too. The shelf deliberately excludes them.
            let cards = model.listedTasks.filter { $0.isRetainedCard && !$0.hidden }
            guard cards.count == 1, let id = cards.first?.id, let source = model.work.view(id)?.selected,
                  let original = model.work.artifact(source) else {
                throw AppError.message("The first command did not deliver one retained project. Open \(cards.count), views \(model.work.snapshot.views.count), detached \(model.detachedIDs.count).")
            }
            let mounted = try await deliveredWeb(id,model:model,launcher:delegate,containing:["苔庭","雨巷","雪桥"])
            let marked = try await mounted.evaluateJavaScript("""
                (()=>{const choices=[...document.querySelectorAll('button,[role=button]')];
                const choice=choices.find(b=>b.innerText.trim()==='雨巷');if(!choice)return false;
                choice.dataset.trialClick='selected';return true})()
                """) as? Bool
            guard marked == true else { throw AppError.message("The requested scene button is absent.") }
            try await CardAppProbe.click(mounted,"[data-trial-click]")
            try await waitFor {
                guard let current = model.work.artifact(source), current.values != original.values else { return false }
                return try await mounted.evaluateJavaScript("document.body.innerText.split('雨巷').length>2") as? Bool == true
            }
            checks.append("The command bar created a stage selector. A native click changed the visible scene and saved data.")
            record()
            try await send("给这块换景牌再加一个叫月港的景，按钮和前面三个放在一起。不要改变我已经选的景。",to:id)
            guard model.work.view(id)?.selected == source else { throw PipelineFailure.targetUnavailable }
            let revised = try await deliveredWeb(id,model:model,launcher:delegate,containing:["苔庭","雨巷","雪桥","月港"])
            guard try await revised.evaluateJavaScript("document.body.innerText.split('雨巷').length>2") as? Bool == true
            else { throw AppError.message("The revision discarded the selected scene.") }
            checks.append("A natural-language edit added a fourth scene on the same project and preserved the selection.")
            record()
            model.closeTask(id)
            model.work = WorkRepository(defaults:model.preferences,recoverInterrupted:true)
            guard model.work.view(id)?.closed == true else { throw PipelineFailure.execution }
            let existing = Set(model.work.snapshot.artifacts.keys)
            try await send("又要排练了，把小剧场切换布景用的那个小工具调出来，我接着用。")
            guard model.listedTasks.contains(where:{ $0.id == id && !$0.hidden }), model.work.view(id)?.selected == source,
                  Set(model.work.snapshot.artifacts.keys) == existing else { throw AppError.message("The command did not recover the same saved project.") }
            let reopened = try await deliveredWeb(id,model:model,launcher:delegate,containing:["苔庭","雨巷","雪桥","月港"])
            guard try await reopened.evaluateJavaScript("document.body.innerText.split('雨巷').length>2") as? Bool == true
            else { throw AppError.message("The reopened project lost the selection.") }
            checks.append("A global paraphrase reopened the original project with its edited scene list and previous selection.")
            record()
            try await send("打开呀",to:id)
            _ = try await deliveredWeb(id,model:model,launcher:delegate,containing:["雨巷","月港"])
            guard Set(model.work.snapshot.artifacts.keys) == existing, model.work.view(id)?.selected == source else {
                throw PipelineFailure.targetUnavailable
            }
            checks.append("A follow-up from the visible conversation returned to the same rendered project.")
            model.closeTask(id)
            try await send("来个排练换景用的")
            _ = try await deliveredWeb(id,model:model,launcher:delegate,containing:["雨巷","月港"])
            guard Set(model.work.snapshot.artifacts.keys) == existing, model.work.view(id)?.selected == source else {
                throw PipelineFailure.targetUnavailable
            }
            checks.append("A short description reused the closed edited project without creating a replacement.")
            record()
            try await send("帮我做个能和 AI 聊天的小窗口，我想输入消息，连续追问，保留对话记录。")
            let added = Set(model.work.snapshot.artifacts.keys).subtracting(existing)
            guard added.count == 1, let chat = model.work.snapshot.views.values.first(where:{ added.contains($0.selected) }),
                  chat.id != id else { throw AppError.message("The independent conversation project was not delivered.") }
            func chatReady() async throws {
                let page = try await deliveredWeb(chat.id,model:model,launcher:delegate,containing:[])
                try await waitFor {
                    try await page.evaluateJavaScript("""
                        [...document.querySelectorAll('textarea,input,[contenteditable=true],[role=textbox]')].some(
                          el=>el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}) && !el.disabled && !el.readOnly)
                        """) as? Bool == true
                }
            }
            try await chatReady()
            let before = Set(model.work.snapshot.views.keys)
            model.closeTask(chat.id)
            try await send("来个 对话 ai 的")
            try await chatReady()
            guard Set(model.work.snapshot.views.keys) == before, model.work.view(chat.id)?.selected == chat.selected,
                  Set(model.work.snapshot.artifacts.keys) == existing.union(added) else {
                throw AppError.message("A short request duplicated a project or replaced its original content.")
            }
            checks.append("The reported request reopened the same chat with a visible editable input while an unrelated project remained open.")
        } catch {
            failures.append(error.localizedDescription)
            if let message = model.messages.last(where:{ !$0.isUser })?.text, JevRequestTriage.eligible(message) {
                failures.append(String(message.prefix(220)))
            }
        }
        do {
            guard AcceptanceModel.active else { throw PipelineFailure.execution }
            let before = Set(model.work.snapshot.artifacts.keys)
            try await send("给我做个织物配色小样卡。左右等宽两块纯色，左边 #BF4020，右边 #2060BF。用 Copy swatch 按钮把这块 160×80 的无字色样复制为 PNG 图片，用 Copy codes 按钮复制纯文本 #BF4020 #2060BF。")
            guard let view = model.work.snapshot.views.values.first(where:{ !before.contains($0.selected) }) else {
                throw AppError.message("The swatch project was not delivered.")
            }
            let page = try await deliveredWeb(view.id,model:model,launcher:delegate,containing:["Copy swatch","Copy codes"])
            guard let session = page.uiDelegate as? CardAppSession, session.privateClipboard else { throw PipelineFailure.presentation }
            for label in ["Copy codes","Copy swatch"] {
                let marked = try await page.callAsyncJavaScript("""
                    const target=[...document.querySelectorAll('button,[role=button]')].find(el=>el.innerText.trim()===label);
                    if (!target) return false;
                    document.querySelectorAll('[data-test-copy]').forEach(el=>el.removeAttribute('data-test-copy'));
                    target.dataset.testCopy='yes'; return true;
                    """,arguments:["label":label],in:nil,contentWorld:.page) as? Bool
                guard marked == true else { throw AppError.message("Missing " + label) }
                try await CardAppProbe.click(page,"[data-test-copy]")
                if label == "Copy codes" {
                    try await waitFor { session.copied == "#BF4020 #2060BF" }
                    checks.append("The color codes are pasteable as exact text.")
                } else {
                    try await waitFor { session.clipboardReceipt?.format == .png }
                    guard let bytes = session.clipboardReceipt?.bytes, let image = NSBitmapImageRep(data:bytes),
                          image.pixelsWide == 160, image.pixelsHigh == 80,
                          let left = image.colorAt(x:40,y:40)?.usingColorSpace(.sRGB),
                          let right = image.colorAt(x:120,y:40)?.usingColorSpace(.sRGB),
                          abs(left.redComponent - 191/255.0) < 0.02, abs(left.greenComponent - 64/255.0) < 0.02,
                          abs(left.blueComponent - 32/255.0) < 0.02, abs(right.redComponent - 32/255.0) < 0.02,
                          abs(right.greenComponent - 96/255.0) < 0.02, abs(right.blueComponent - 191/255.0) < 0.02
                    else { throw AppError.message("Incorrect pasted swatch dimensions or colors.") }
                    checks.append("The pasted textile swatch is a 160×80 PNG with the requested colors in order.")
                }
            }
        } catch { failures.append("Textile swatch: " + error.localizedDescription) }
        delegate.panel.orderOut(nil)
        delegate.commandPanel?.orderOut(nil)
        for id in model.detachedIDs { model.removePresentation(id) }
        trial.finish()
        record(finished: true)
        exit(failures.isEmpty ? 0 : 1)
    }

    static func run(_ folder:URL) async -> Bool {
        var rows = [[String:Any]]()
        for software in [false,true] {
            let trial = FreshExperiment(), model = trial.model, focus = BackgroundFocusCheck()
            let panel = ShellPanel(contentRect:NSRect(x:-18500,y:-18500,width:500,height:380),
                styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            defer { panel.orderOut(nil); trial.finish(); Diagnostics.benchmarkEvents = nil }
            let prompt = software
                ? "给地图修复室做一个能反复用的小工具。每次输一张待修地图的档号，按登记就把它追加到下面的队列。从空队列开始，不要样例。关掉再打开，之前登记的档号还要能看到。"
                : "排练室在找三人共同有空的时段。青禾 13:10–14:20 和 15:00–16:30，栖川 13:40–14:50 和 15:30–16:10，黎音 13:25–14:00 和 15:10–16:00。三人都在场的是哪两段？只在这里答。"
            var row:[String:Any] = ["prompt":prompt,"ok":false]
            var alerts = [String]()
            let d = model.$dialogue.sink { if case .notice(let text,_) = $0 { alerts.append(text) } }
            let f = model.$feedback.sink { if let receipt = $0 { alerts.append(receipt.text) } }
            defer { d.cancel(); f.cancel() }
            do {
                Diagnostics.benchmarkEvents = []
                model.selectChat(true); model.commandPanelVisible = true
                let composer = NSHostingView(rootView:CommandWindowView(model:model))
                panel.contentView = composer; panel.orderBack(nil)
                try await Task.sleep(for:.milliseconds(140))
                guard let field = model.composerField, panel.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else { throw PipelineFailure.presentation }
                editor.insertText(prompt,replacementRange:editor.selectedRange())
                guard model.command == prompt, field.control(field,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))) else { throw PipelineFailure.presentation }
                await model.dialogueJob?.value
                let runs = model.commandRuns
                for run in runs { await run.job?.value }
                row["completion"] = runs.map { $0.completion.goal.rawValue }
                row["answers"] = model.messages.filter { !$0.isUser }.map(\.text)
                let cards = model.sideTasks.filter(\.isRetainedCard)
                row["cards"] = cards.map(\.title)
                if software {
                    guard cards.count == 1, let card = cards.first, let stored = model.work.view(card.id) else { throw AppError.message("No single independent saved tool") }
                    let host = NSHostingView(rootView:Detail(model:model,id:card.id))
                    panel.contentView = host; host.layoutSubtreeIfNeeded()
                    let ids = (0..<2).map { _ in "M-" + UUID().uuidString.prefix(7) }
                    for id in ids {
                        try await waitFor {
                            guard let w = web(host) else { return false }
                            guard try await w.evaluateJavaScript("""
                              (()=>{const field=document.querySelector('input[data-field],textarea[data-field]'),btn=document.querySelector('button[data-action]');if(!field||!btn)return false;field.value='\(id)';field.dispatchEvent(new Event('input',{bubbles:true}));field.dispatchEvent(new Event('change',{bubbles:true}));return true})()
                              """) as? Bool == true else { return false }
                            try await CardAppProbe.click(w, "button[data-action]")
                            return true
                        }
                        try await waitFor {
                            guard let w = web(host) else { return false }
                            return (try await w.evaluateJavaScript("document.body.innerText") as? String ?? "").contains(id)
                        }
                    }
                    model.work.closeView(card.id)
                    panel.contentView = nil
                    let restored = AppModel(defaults:UserDefaults(suiteName:trial.suite)!)
                    restored.isLiveTest = true
                    defer { restored.taskClock?.invalidate(); restored.taskRuntime.stopAll(); restored.browser.dispose() }
                    guard restored.work.view(card.id)?.closed == true, restored.work.view(card.id)?.selected == stored.selected else { throw PipelineFailure.execution }
                    restored.work.showView(card.id); try restored.projectWorkView(card.id)
                    let reopened = NSHostingView(rootView:Detail(model:restored,id:card.id))
                    panel.contentView = reopened; reopened.layoutSubtreeIfNeeded()
                    try await waitFor {
                        guard let w = web(reopened) else { return false }
                        let text = try await w.evaluateJavaScript("document.body.innerText") as? String ?? ""
                        row["afterReopen"] = text
                        return ids.allSatisfy(text.contains)
                    }
                    row["ids"] = ids
                } else {
                    guard case .exchange(let answer,_) = model.dialogue, model.messages.contains(where:{ !$0.isUser && $0.text == answer }),
                          cards.isEmpty else { throw AppError.message("Answer not delivered in the original bar") }
                    let pattern = #"[0-9]{1,2}[:：][0-9]{2}"#
                    let times = answer.ranges(of:try Regex(pattern)).map { String(answer[$0]).replacingOccurrences(of:"：",with:":") }
                    guard times == ["13:40","14:00","15:30","16:00"] else { throw AppError.message("Different common intervals. Inspect the recorded answer.") }
                }
                row["ok"] = alerts.isEmpty && !focus.tookFocus && !panel.isKeyWindow && runs.allSatisfy { $0.completion.goal == .completed }
            } catch { row["error"] = error.localizedDescription }
            row["attention"] = alerts
            row["trace"] = Diagnostics.benchmarkEvents ?? []
            rows.append(row)
            do { try JSONSerialization.data(withJSONObject:rows,options:[.prettyPrinted,.sortedKeys]).write(to:folder.appendingPathComponent("goal-protocol.json"),options:.atomic) } catch { return false }
        }
        return rows.allSatisfy { $0["ok"] as? Bool == true }
    }
}
#endif
