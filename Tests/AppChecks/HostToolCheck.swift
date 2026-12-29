#if DEBUG
import AppKit
import WebKit
import SwiftUI

/// The real dispatcher with synthetic external inputs and an isolated review UI.
@MainActor enum HostToolCheck {
    static func run() async -> Never {
        guard CommandLine.arguments.contains("--background-checks"), !CommandLine.arguments.contains("--allow-live-services"),
              NSApp.activationPolicy() == .prohibited else { exit(2) }
        var checks = [String](), failures = [String]()
        for selected in [false,true] {
            do { try await LocalProgramCheck.fileDelivery(&checks,chosenFolder:selected) }
            catch { failures.append(error.localizedDescription) }
        }
        func verify(_ ok:Bool,_ label:String) throws {
            guard ok else { throw AppError.message(label) }
            checks.append(label)
        }
        func exercise(_ label:String, _ body:(AppModel) async throws -> Void) async {
            let trial = FreshExperiment()
            defer { trial.finish(); OperationReview.checkConsent = nil }
            let agent = trial.model.agent
            agent.currentRequest = "Convert the dataset, report its progress and save the result"
            agent.nativeRequestActive = true
            OperationReview.checkConsent = { _ in true }
            do { try await body(trial.model) }
            catch { failures.append(label + " — " + error.localizedDescription) }
        }
        await exercise("object conversation") { try await CardObjectCheck.conversation($0,verify) }
        await exercise("image object") { try await CardObjectCheck.image($0,verify) }
        await exercise("collection exchange") { try await CardExchangeCheck.collections($0,verify) }
        await exercise("vector ports") { try await CardExchangeCheck.vectorPorts($0,verify) }
        await exercise("related lists") { try await CardExchangeCheck.lists($0,verify) }
        await exercise("program exchange") { try await CardExchangeCheck.programs($0,verify) }
        await exercise("direct file input") { try await CardObjectCheck.directInput($0,verify) }
        await exercise("local projections") { try await CardObjectCheck.projections($0,verify) }
        await exercise("region check") { _ in try await CardObjectCheck.regionProbe(verify) }
        await exercise("editable results") { try await CardObjectCheck.editableResults($0,verify) }
        await exercise("file object") { try await CardObjectCheck.files($0,verify) }
        await exercise("list object") { try await CardObjectCheck.list($0,verify) }
        await exercise("shared result") { try await CardObjectCheck.results($0,verify) }
        await exercise("note object") { try await CardObjectCheck.note($0,verify) }
        await exercise("queue") { try await queue($0,verify) }
        await exercise("service policy") { try await policy($0,verify) }
        await exercise("structured targets") { try await targets($0,verify) }
        await exercise("polling") { try await polling($0,verify) }
        await exercise("query recovery") { try await retryQuery($0,verify) }
        for outcome in ["timeout","stale","denied","failed","revoked","gateway"] {
            await exercise("readback " + outcome) { try await serviceProof($0,verify,outcome:outcome) }
        }
        for scenario in ["issued","unknown","mismatch","untrusted"] {
            await exercise("issued reference " + scenario) { try await issuedReference($0,verify,scenario:scenario) }
        }
        await exercise("bar recovery") { try await barRecovery($0,verify) }
        await exercise("server proof") { try await serverProof($0,verify) }
        await exercise("server") { try await server($0,verify) }
        await exercise("folder") { try await folder($0,verify) }
        await exercise("programs") { try await programs($0,verify) }
        await exercise("transfer consent") { try await transferConsent($0,verify) }
        await exercise("nested file") { try await nestedFile($0,verify) }
        await exercise("card") { try await card($0,verify) }
        await exercise("compute") { try await compute($0,verify) }
        await exercise("WebKit gestures") { try await browser($0,verify) }
        await exercise("composition") { try await composedTransfer($0,verify) }
        await exercise("schedule") { try await schedule($0,verify) }
        await exercise("runtime selection to file") { try await selectedReport($0,verify) }
        await exercise("bar export") { try await inputChain($0,verify,early:true) }
        await exercise("bar reorder") { try await inputChain($0,verify,early:false) }
        var render = ""
        await exercise("service consent") { try await serviceConsent($0,verify) }
        await exercise("review settings") { render = try await settings($0,verify) }
        let report:[String:Any] = ["settingsRender":render,"checks":checks,"ok":failures.isEmpty,"error":failures.joined(separator:"\n")]
        try? JSONSerialization.data(withJSONObject:report,options:.prettyPrinted).write(to:URL(fileURLWithPath:"/tmp/orvlet-host-tools.json"))
        exit(failures.isEmpty ? 0:1)
    }

    typealias Check = (Bool,String) throws -> Void
    static let base = "http://127.0.0.1:19244/conversion"
    static func http(_ url:String,_ method:String = "GET") -> [String:Any] {
        ["url":url,"method":method,"authorization":"requested"]
    }
    static func reply(_ request:URLRequest,_ text:String) -> (Data,HTTPURLResponse) {
        (Data(text.utf8), HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!)
    }
    static func rejected(_ work:() async throws -> Void) async -> Bool {
        do { try await work(); return false } catch { return true }
    }
    static func workspace(_ agent:AgentController) throws -> URL {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:destination,withIntermediateDirectories:false)
        agent.selectedFolder = try FolderWorkspace(destination)
        return destination
    }

    static func queue(_ model:AppModel, _ check:Check) async throws {
        let agent = model.agent
        let dest = try workspace(agent)
        defer { try? FileManager.default.removeItem(at:dest) }
        var submit = http(base+"/start","POST")
        submit["json"] = ["items":Array(repeating:"chunk",count:3200)]
        submit["stepID"] = "convert-1"
        let started = try await agent.execute("http_request",submit)
        let duplicate = try await agent.execute("http_request",submit)
        try check(started["status"] as? Int == 202 && started["location"] as? String == base+"/status" &&
                  started["retryAfter"] as? Int == 0 && duplicate["response"] as? String == started["response"] as? String,
                  "A structured submission over 16 KiB retains a safe status link and retry hint")
        var alternate = submit
        alternate["url"] = base.replacingOccurrences(of:"127.0.0.1",with:"localhost")
        alternate["segments"] = ["start"]
        let normalized = try await agent.execute("http_request",alternate)
        try check(normalized["response"] as? String == started["response"] as? String,
                  "Canonical destination and segmented destination share a single logical write")
        guard let location = started["location"] as? String else { throw PipelineFailure.execution }
        var read = http(location)
        read["waitFor"] = ["pointer":"/stage","equals":["ready"],"interval":0.25,"seconds":4] as [String:Any]
        let progress = try await agent.execute("http_request",read)
        let json = try JSONSerialization.jsonObject(with:Data((progress["response"] as? String ?? "").utf8)) as? [String:Any]
        try check(progress["observations"] as? Int == 2 && progress["waitStatus"] as? String == "matched" &&
                  json?["requests"] as? Int == 1,"One write and two fresh observations advance the queue")
        let result = try await agent.execute("http_request",http(base+"/result"))
        guard let handle = result["resource"] as? String else { throw PipelineFailure.execution }
        let file = "table.bin"
        let bytes = Data([0,21,255,1,2,3])
        let saved = try await agent.execute("workspace_files",["saveResources":[file:handle]])
        let actual = try Data(contentsOf:dest.appendingPathComponent(file))
        try check(saved["verified"] as? Bool == true && actual == bytes &&
                  (saved["saved"] as? [[String:Any]])?.first?["sha256"] as? String == result["sha256"] as? String,
                  "Actual loopback bytes are saved and checked under the selected directory")
        try check(await rejected { _ = try await agent.execute("workspace_files",["saveResources":["../bad.bin":handle]]) },
                  "Resource saves cannot escape the selected directory")
        try check(await rejected { _ = try await agent.execute("http_request",http(base+"/redirect")) },"Loopback transport never follows a redirect")
        try check(await rejected { _ = try await agent.execute("http_request",submit.merging(["json":["items":["x"]]]) { _,v in v }) },
                  "Reusing a write ID for a different effect is rejected")
        submit["stepID"] = "convert-2"
        let other = try await agent.execute("http_request",submit)
        try check(other["response"] as? String != started["response"] as? String,"Separate logical effects with identical payloads can each run once")
    }

    typealias Object = [String:Any]
    static func programs(_ model:AppModel, _ check:Check) async throws {
        let agent = model.agent
        let dest = try workspace(agent)
        defer { try? FileManager.default.removeItem(at:dest) }
        let calls:[Object] = [
            ["tool":"http_request","id":"submit","arguments":http(base+"/start","POST"),
             "links":[["source":"data","pointer":"/request","target":"/json/items"]]],
            ["tool":"http_request","id":"progress","arguments":["method":"GET","authorization":"requested",
                "waitFor":["pointer":"/stage","equals":["ready"],"interval":0.25,"seconds":4] as Object] as Object,
             "links":[["source":"submit","pointer":"/location","target":"/url"]]],
            ["tool":"http_request","id":"get","arguments":http(base+"/result")],
            ["tool":"workspace_files","id":"save","arguments":Object(),
             "links":[["source":"get","pointer":"/resource","target":"/saveResources/spectrum.bin"]]]
        ]
        let code = """
            const h=input.host;
            if(!h) return {request:'submit',data:{request:input.source.split(',')}};
            if(h.id==='submit') return {request:'progress',carry:h.result.body.accepted};
            if(h.id==='progress'&&h.result.waitStatus==='matched'&&h.result.body.requests===h.carry) return {request:'get'};
            if(h.id==='get') return {request:'save',carry:h.result.sha256};
            return {state:{ok:String(h.result.verified&&h.result.saved[0].sha256===h.carry)}};
            """
        let args:Object = ["hostCalls":calls,"code":code,"input":["source":"21,29"]]
        let result = try await agent.execute("run_code",args)
        let saved = try Data(contentsOf:dest.appendingPathComponent("spectrum.bin"))
        try check(((result["result"] as? Object)?["state"] as? [String:String])?["ok"] == "true" && saved == Data([0,21,255,1,2,3]),
                  "JS delegates a computed body, follows Location, waits, saves an actual binary and compares its verified digest")
        for target in ["/method","/authorization","/url","/service","/stepID","/goal"] {
            var op = calls[0]
            op["links"] = [["source":"input","pointer":"/source","target":target]]
            try check(await rejected { _ = try ProgramInvocation.bindings([op],background:false) },
                      "A data binding cannot overwrite " + target)
        }
        try check(await rejected { _ = try ProgramInvocation.bindings(calls,background:true) },
                  "An unattended worker cannot inherit these operations")
        let python = """
            import json
            h=inputs.get('host')
            if not h:
                print(json.dumps({'request':'get','carry':[1,2]}))
            else:
                with open(inputs['resources']['host0'],'rb') as item:
                    data=item.read()
                assert len(data)==h['result']['bytes']
                print(json.dumps({'sum':sum(data)+sum(h['carry'])}))
            """
        let run = try await agent.execute("run_python",["code":python,"hostCalls":[calls[2]]])
        try check((run["result"] as? Object)?["sum"] as? Int == 285,
                  "A Python continuation reads the same receipt as a read-only file in the private runtime")
    }

    static func transferConsent(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent
        let original = ToolExecutionContext.beforeExecutionCheck
        defer { ToolExecutionContext.beforeExecutionCheck = original }
        var publicCalls = 0, reviews = 0
        ToolExecutionContext.beforeExecutionCheck = { tool in
            if tool == "search_public" || tool == "read_public" {
                publicCalls += 1
                throw PipelineFailure.targetUnavailable // never perform a live search
            }
        }
        OperationReview.checkConsent = { _ in reviews += 1; return false }
        let local:Object = ["id":"sample","tool":"device_capabilities","arguments":["operation":"read","id":"thermal"]]
        let publicCall:Object = ["id":"out","tool":"read_public","arguments":["urls":["https://example.invalid/index"]]]
        let code = """
            const h=input.host;
            if(!h) return {request:'sample'};
            if(h.id==='sample' && h.result.values.pressure!=null) return {request:'out'};
            return {state:{sent:'no'}};
            """
        let blocked = await rejected { _ = try await agent.execute("run_code",["code":code,"hostCalls":[local,publicCall]]) }
        try check(blocked && publicCalls == 0 && reviews == 1,
                  "Choosing a fixed public request after a local observation requires consent before dispatch")
        let search:Object = ["id":"find","tool":"search_public","arguments":Object(),
                             "links":[["source":"data","pointer":"/terms","target":"/query"]]]
        let searchCode = "if(!input.host)return {request:'find',data:{terms:'phase transitions'}};return {state:{sent:'no'}}"
        let query = await rejected { _ = try await agent.execute("run_code",["code":searchCode,"hostCalls":[search]]) }
        try check(query && publicCalls == 0 && reviews == 2,
                  "A computed search term has its own review and cannot reach a provider after denial")
        let options = try ProgramInvocation.bindings([publicCall],background:true)
        try check(options.count == 1,"A fixed public read can still run as a public-only background calculation")
    }

    static func nestedFile(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent, ledger = agent.executionLedger
        let destination = try workspace(agent)
        defer { try? FileManager.default.removeItem(at:destination) }
        let received = try await agent.execute("http_request",http(base+"/result"))
        guard let material = received["resource"] as? String else { throw PipelineFailure.execution }
        try ledger.declare([.init(result:"Record",evidence:.file,filename:"take.bin"),.init(result:"Second file",evidence:.file)])
        func program(_ name:String) -> Object {
            let step:Object = ["id":"archive","tool":"workspace_files","goal":0,
                                "arguments":["saveResources":[name:material]]]
            return ["hostCalls":[step],"code":"if(!input.host) return {request:'archive'}; throw Error('interrupted after commit')"]
        }
        let wrong = await rejected { _ = try await agent.execute("run_code",program("wrong.bin")) }
        let rejectedPath = destination.appendingPathComponent("wrong.bin")
        try check(wrong && !FileManager.default.fileExists(atPath:rejectedPath.path) && ledger.fulfilled.isEmpty,
                  "A mismatched delegated file goal is rejected before writing")
        let interrupted = await rejected { _ = try await agent.execute("run_code",program("take.bin")) }
        let bytes = try Data(contentsOf:destination.appendingPathComponent("take.bin"))
        try check(interrupted && ledger.fulfilled[0]?.result["verified"] as? Bool == true && !ledger.complete &&
                  bytes == Data([0,21,255,1,2,3]), "A verified nested save survives failure of the calling program, leaving other deliveries open")
        OperationReview.checkConsent = { _ in false }
        let same = try await agent.execute("workspace_files",["saveResources":["take.bin":material]],goal:0)
        try check(same["verified"] as? Bool == true && ledger.fulfilled.count == 1,
                  "Direct resumption reuses that receipt without issuing a second save")
    }

    static func card(_ model:AppModel,_ check:Check) async throws {
        let raw:Object = ["id":"load","tool":"http_request",
                          "arguments":["method":"GET","url":base+"/status"],"sample":["body":["stage":"simulated"]]]
        let calls = try JSONDecoder().decode([ProgramInvocation].self,from:JSONSerialization.data(withJSONObject:[raw]))
        let code = "if(!input.host)return {request:'load'};return {state:{value:input.host.result.body.stage}}"
        let target = try TaskSurface(title:"Lab",markup:CardMarkup(
            html:"<button data-action='read'>Read</button><span data-bind='value'></span>",
            compactHTML:"<span data-bind='value'></span>",css:""),fields:[],
            actions:[TaskSurfaceAction(hostCalls:calls,id:"read",kind:.code,code:code)],
            state:["value":"initial"],checks:[TaskActionCheck(action:"read",input:[:],expected:["value":"simulated"])]).validated()
        var asked = 0
        OperationReview.checkConsent = { _ in asked += 1; return true }
        let evidence = try await TaskVerification.validateActions(target,runtime:model.taskCode,required:true)
        try check(asked == 0 && evidence["read"]?.contains("fictional") == true,"Card preview tests fictional receipts and cannot issue an operation")
        var automatic = target
        automatic.onCreate = "read"
        try check(await rejected { _ = try automatic.validated() },"A saved card cannot auto-run a reviewed operation")
        let id = try model.work.retain(title:target.title,values:target.state,definition:.init(surface:target),design:WorkDesign(markup:target.markup),goalID:nil)
        let view = UUID()
        try model.work.putView(WorkView(id:view,artifacts:[id],selected:id,layout:.single,title:target.title))
        try model.projectWorkView(view)
        try check(model.performWorkAction(viewID:view,action:"read",fields:[:],userInitiated:false) == nil,"No gesture means no host call")
        let shell = GoalProtocolCheck.launcher(model)
        defer { shell.commandPanel?.orderOut(nil); shell.panel.orderOut(nil); model.removePresentation(view) }
        guard model.selectTask(view,expanded:true) else { throw PipelineFailure.presentation }
        let page = try await GoalProtocolCheck.deliveredWeb(view,model:model,launcher:shell,containing:["Read","initial"])
        _ = try await page.evaluateJavaScript("document.querySelector('[data-action]').click()")
        try await Task.sleep(for:.milliseconds(100))
        try check(asked == 0 && model.work.artifact(id)?.values["value"] == "initial",
                  "A synthetic click in WebKit cannot use a saved card's host operation")
        try await CardAppProbe.click(page,"[data-action='read']")
        try await GoalProtocolCheck.waitFor { model.work.artifact(id)?.values["value"] == "ready" || model.work.artifact(id)?.issue != nil }
        guard let item = model.work.artifact(id) else { throw PipelineFailure.execution }
        let rendered = try await GoalProtocolCheck.deliveredWeb(view,model:model,launcher:shell,containing:["Read","ready"])
        try check(asked == 1 && item.values["value"] == "ready" && item.issue == nil,
                  "The live card button saves a real answer instead of its simulation: " + (item.issue ?? item.status))
        OperationReview.checkConsent = { _ in asked += 1; return false }
        try await CardAppProbe.click(rendered,"[data-action='read']")
        try await GoalProtocolCheck.waitFor { model.work.artifact(id)?.issue != nil }
        _ = try await GoalProtocolCheck.deliveredWeb(view,model:model,launcher:shell,containing:["ready"])
        try check(asked == 2 && model.work.artifact(id)?.values["value"] == "ready" && model.work.artifact(id)?.issue != nil,
                  "A second click needs fresh consent and a denial preserves the last value")
    }

    static func compute(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent
        let args:Object = ["seconds":16,"code":"import resource,time; time.sleep(12.20); print(resource.getrlimit(resource.RLIMIT_CPU)[0])"]
        model.preferences.set("ask",forKey:OperationReview.modeKey)
        var approvals = 0
        OperationReview.checkConsent = { _ in approvals += 1; return false }
        try check(await rejected { _ = try await agent.execute("run_python",args) } && agent.localProgram == nil && approvals == 1,
                  "Denying extended computation starts no process")
        model.preferences.set("automatic",forKey:OperationReview.modeKey)
        let result = try await agent.execute("run_python",args)
        try check(approvals == 1 && (result["console"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines) == "16",
                  "Bound isolated Python runs within its extended CPU budget without a second question")
        let job = Task { try await agent.execute("run_python",["seconds":18,"code":"import time; time.sleep(15); print('late')"]) }
        try await Task.sleep(for:.milliseconds(300))
        job.cancel()
        let start = ContinuousClock.now
        try check(await rejected { _ = try await job.value } && ContinuousClock.now < start + .seconds(3) && agent.localProgram?.passed == false,
                  "Cancellation stops a longer job without certifying a late result")
    }

    static func composedTransfer(_ model:AppModel,_ check:Check) async throws {
        let before = CardInference.completionCheck
        defer { CardInference.completionCheck = before }
        var sent = [[String]]()
        CardInference.completionCheck = { payload,_ in
            sent.append(payload.dropFirst().compactMap { $0["content"] as? String })
            return ["content":"Inspected"]
        }
        let left = try model.work.retain(title:"Orchard",values:["notes":"New saplings","other":"Keep here"],
            definition:WorkDefinition(),design:WorkDesign(),goalID:nil)
        let rules = ProjectProgram(source:.field,steps:[.init(op:.generate,instruction:"Review field observations")],button:"Review",history:true)
        let card = TaskSurface(title:"Inspection",markup:CardMarkup(
            html:"<textarea data-field='input'></textarea><button data-action='process'>Review</button>",
            compactHTML:"<span data-bind='workflowStatus'></span>",css:""),fields:["input"],
            actions:[.init(workflow:rules,id:"process",kind:.workflow)],state:["input":"Before","workflowStatus":"Ready","result":"Earlier"])
        let right = try model.work.retain(title:card.title,values:card.state,definition:.init(surface:card),design:.init(markup:card.markup),goalID:nil)
        let original = UUID()
        try model.work.putView(.init(id:original,artifacts:[right],selected:right,layout:.single,title:card.title))
        guard let initial = model.work.artifact(right),
              model.work.update(right,expecting:initial.revision,{ $0.cardHistory = [CardTurn(input:"Older question",output:"Older answer")] })
        else { throw PipelineFailure.execution }
        let viewID = UUID()
        let link = WorkComposition.Control(name:"review",result:right,action:"process",inputs:["input":"source"])
        let combined = WorkComposition(values:[.init(name:"source",result:left,key:"notes")],controls:[link])
        let markup = CardMarkup(html:"<span data-bind='source'></span><button data-action='review'>Inspect</button>",
                                compactHTML:"<span data-bind='source'></span>",css:"")
        let view = WorkView(id:viewID,artifacts:[left,right],selected:left,layout:.together,title:"Tree log",markup:markup,composition:combined)
        try model.work.putView(view)
        _ = try combined.surface(view,in:model.work).validated()
        try check(model.performWorkAction(viewID:viewID,action:"review",fields:[:],userInitiated:false) == nil && sent.isEmpty,
                  "Displaying or automatically refreshing a joint view cannot send a field")
        OperationReview.checkConsent = { _ in false }
        await model.performWorkAction(viewID:viewID,action:"review",fields:[:])?.value
        try check(sent.isEmpty && model.work.artifact(right)?.values["input"] == "Before","Denial preserves the other project's input and skips inference")
        OperationReview.checkConsent = { _ in
            if let v = model.work.artifact(left) { _ = model.work.update(left,expecting:v.revision,{ $0.values["notes"] = "Changed" }) }
            return true
        }
        await model.performWorkAction(viewID:viewID,action:"review",fields:[:])?.value
        try check(sent.isEmpty && model.work.artifact(right)?.values["input"] == "Before","Changing the bound reading during consent invalidates the transfer")
        OperationReview.checkConsent = { _ in true }
        await model.performWorkAction(viewID:viewID,action:"review",fields:[:])?.value
        try check(sent == [["Changed"]] && model.work.artifact(right)?.values["result"] == "Inspected" &&
                  model.work.artifact(right)?.cardHistory?.count == 1,
                  "An approved action on a nonselected project uses only the mapped field, with no inherited history")
        let args:Object = ["result":right.uuidString,"view":original.uuidString,"action":"process","fields":["input":"Fresh leaf"]]
        let agent = model.agent
        try check(await rejected { _ = try await agent.execute("operate_result",args) } && sent.count == 1,
                  "The agent must inspect the target before invoking an outbound operation")
        _ = try await agent.execute("inspect_results",["valuesFor":[right.uuidString]])
        _ = try await agent.execute("operate_result",args)
        try check(sent.last == ["Fresh leaf"] && sent.count == 2,"Agent and direct joint-view calls use the same explicit transfer boundary")
        var localCard = card
        localCard.actions[0].workflow = ProjectProgram(source:.field,steps:[
            .init(op:.transform,code:"return {state:{text:input.text.toUpperCase()}}")
        ],button:"Convert",label:"Text",sample:"abc",expected:"ABC")
        let local = try model.work.retain(title:"Uppercase",values:localCard.state,definition:.init(surface:localCard),
                                          design:.init(markup:localCard.markup),goalID:nil)
        let binding = WorkComposition.Control(name:"review",result:local,action:"process",inputs:["input":"source"])
        let mapping = WorkComposition(values:combined.values,controls:[binding])
        let pair = WorkView(id:UUID(),artifacts:[left,local],selected:left,layout:.together,title:"Converted",markup:markup,composition:mapping)
        try model.work.putView(pair)
        var prompts = 0
        OperationReview.checkConsent = { _ in prompts += 1; return false }
        model.preferences.set("ask",forKey:OperationReview.modeKey)
        await model.performWorkAction(viewID:pair.id,action:"review",fields:[:])?.value
        try check(prompts == 1 && model.work.artifact(local)?.workflowOutput == nil,"Always Ask can decline a local transfer")
        model.preferences.set("automatic",forKey:OperationReview.modeKey)
        await model.performWorkAction(viewID:pair.id,action:"review",fields:[:])?.value
        guard let output = model.work.artifact(local)?.workflowOutput else { throw PipelineFailure.execution }
        let text = try String(contentsOf:model.attachmentURL(output),encoding:.utf8)
        try check(prompts == 1 && text == "CHANGED" && sent.count == 2,"The same binding to a local workflow produces exact bytes with no extra prompt or transmission")
    }

    private actor Agenda:ScheduleStore {
        var records:[ScheduleEvent]
        var changes = 0
        var echo = true
        init(_ items:[ScheduleEvent]) { records = items }
        func calendars() -> [ScheduleCalendar] { Array(records.prefix(1)).map(\.calendar) }
        func events(start:Date,end:Date,calendar:String?) -> [ScheduleEvent] {
            records.filter { $0.details.start < end && $0.details.end > start && (calendar == nil || calendar == $0.calendar.id) }
        }
        func commit(_ before:ScheduleEvent,change:ScheduleEvent.Details?,
                    authorize:@escaping @MainActor @Sendable () throws -> Void) async throws -> ScheduleEvent {
            guard let i = records.firstIndex(of:before) else { throw CalendarSnapshotChanged() }
            try await authorize()
            changes += 1
            if let change {
                var replacement = before
                replacement.details = change
                if echo { records[i] = replacement }
                return replacement
            }
            if echo { records.remove(at:i) }
            return before
        }
        func unrelatedEdit() { records[0].details.notes = "A different edit" }
        func swallowCommit() { echo = false }
    }

    static func schedule(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent
        let start = try ScheduleTool.date("2027-02-26T10:00:00Z")
        let source = ScheduleCalendar(id:"privateID",title:"Archive",writable:true)
        let first = ScheduleEvent(calendar:source,identifier:"A",occurrence:nil,modified:nil,repeating:false,attendees:0,
            details:.init(title:"Reading",start:start,end:start.addingTimeInterval(600),allDay:false,timeZone:"UTC",location:"Studio",notes:"Internal",url:""))
        var other = first
        other.identifier = "B"
        let db = Agenda([first,other])
        model.calendarService.scheduleFixture = db
        var reviews = 0
        OperationReview.checkConsent = { _ in reviews += 1; return true }
        let query:Object = ["operation":"query","start":"2027-02-26T09:00:00Z","end":"2027-02-26T11:30:00Z","authorization":"requested"]
        func send(_ args:Object) async throws -> Object {
            try await agent.execute("calendar_events",args.merging(["authorization":"requested"]) { _,new in new })
        }
        let calendars = try await send(["operation":"calendars"])
        try check((calendars["calendars"] as? [Object])?.count == 1 && !JSONText.encode(calendars).contains(source.id),
                  "A scoped Calendar listing does not expose the system identifier")
        let page = try await send(query.merging(["pageSize":1]) { _,v in v })
        let full = try await send(query)
        guard let rows = full["events"] as? [Object], rows.count == 2,
              let token = rows[1]["event"] as? String, let previous = rows[0]["event"] as? String,
              let version = page["version"] as? String else { throw PipelineFailure.execution }
        try check(page["nextOffset"] as? Int == 1 && token != previous && rows[1]["notes"] == nil && rows[1]["location"] == nil,
                  "Two identical events have distinct handles and undisclosed fields remain local")
        let next = query.merging(["offset":1,"version":version] as Object) { _,v in v }
        let previousReviews = reviews
        let pageTwo = try await send(next)
        try check(reviews == previousReviews, "A bound next page needs no extra Calendar approval")
        _ = try await send(query.merging(["pageSize":1]) { _,v in v })
        let moved = try await send(next.merging(["end":"2027-02-26T12:00:00Z"]) { _,v in v })
        try check((pageTwo["events"] as? [Object])?.first?["event"] as? String == token && moved["status"] as? String == "changed" &&
                  moved["events"] == nil && reviews == previousReviews + 1,
                  "A Calendar cursor follows the same range only, even when a different interval matches identical records")
        _ = try await send(query.merging(["pageSize":1]) { _,v in v })
        let wider = try await send(next.merging(["details":["notes"]]) { _,v in v })
        try check(wider["events"] == nil && wider["status"] as? String == "changed","A cursor cannot add Calendar fields")
        let replayed = try await send(next)
        try check(replayed["events"] == nil && replayed["status"] as? String == "changed","A consumed cursor cannot be replayed")
        model.preferences.set("ask",forKey:OperationReview.modeKey)
        let startReviews = reviews
        _ = try await send(query.merging(["pageSize":1]) { _,v in v })
        _ = try await send(next)
        try check(reviews == startReviews + 2,"Always Ask remains effective on the second page")
        model.preferences.set("automatic",forKey:OperationReview.modeKey)
        let edit:Object = ["operation":"update","event":token,"changes":["title":"Read in studio"]]
        OperationReview.checkConsent = { _ in false }
        let denied = await rejected { _ = try await send(edit) }
        let count = await db.changes
        try check(denied && count == 0,"Declining calendar consent leaves the selected event unchanged")
        OperationReview.checkConsent = { _ in true }
        let result = try await send(edit)
        _ = try await send(edit)
        let updated = await db.records
        let after = await db.changes
        try check(result["verified"] as? Bool == true && after == 1 && updated.first == first &&
                  updated[1].details.title == "Read in studio" && updated[1].details.notes == "Internal",
                  "One exact event is updated once and independently read back with all untouched fields")
        let current = try await send(query.merging(["pageSize":1]) { _,v in v })
        await db.unrelatedEdit()
        let changedPage = try await send(next.merging(["version":current["version"]!]) { _,v in v })
        try check(changedPage["status"] as? String == "changed","An unseen Calendar edit invalidates pagination even without a modification timestamp")
        let changed = try await send(["operation":"delete","event":previous])
        let stale = try await send(query.merging(["version":version,"offset":1] as Object) { _,v in v })
        try check(changed["operationPerformed"] as? Bool == false && stale["status"] as? String == "changed",
                  "An intervening edit rejects old deletion authority and stale Calendar pages")
        let refreshed = try await send(query)
        guard let items = refreshed["events"] as? [Object], let firstToken = items[0]["event"] as? String,
              let secondToken = items[1]["event"] as? String else { throw PipelineFailure.execution }
        let deleted = try await send(["operation":"delete","event":firstToken])
        let retained = await db.records
        try check(deleted["verified"] as? Bool == true && retained.count == 1 && retained[0].identifier == "B",
                  "Deletion confirms absence of only the requested occurrence")
        model.preferences.set(false,forKey:"setup.calendar.enabled")
        try check(await rejected { _ = try await send(query) },"Revoking Calendar permission blocks further reads")
        model.preferences.set(true,forKey:"setup.calendar.enabled")
        await db.swallowCommit()
        let uncertain:Object = ["operation":"delete","event":secondToken]
        let lost = await rejected { _ = try await send(uncertain) }
        let repeated = await rejected { _ = try await send(uncertain) }
        let attempts = await db.changes
        try check(lost && repeated && attempts == 3,"Missing Calendar readback cannot turn into a success or blind replay")
        let inspected = try await send(query)
        try check(inspected["total"] as? Int == 1,"An independent read remains available after an uncertain calendar write")
    }

    /// An independent, offline check of the worker-to-document path. The
    /// plan is fixed here. Only program-call-live tests model planning.
    static func selectedReport(_ model:AppModel,_ check:Check) async throws {
        let launcher = GoalProtocolCheck.launcher(model)
        var reads = [Bool](), steps = 0
        ProgramInvocation.observeForCheck = { tool,bound in if tool == .inspectResults { reads.append(bound) } }
        defer {
            ProgramInvocation.observeForCheck = nil
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            for file in model.sideTasks.compactMap(\.workFile) { file.discardUnpublished() }
        }
        let a = Int.random(in:15...400), b = Int.random(in:405...870)
        for (name,mass) in [("North · A",a),("West · B",900),("West · A",b)].shuffled() {
            _ = try model.work.retain(title:name,values:["mass":String(mass)],definition:WorkDefinition(),design:WorkDesign(),goalID:nil)
        }
        let script = """
        const h=input.host;
        if (!h) return {request:'list'};
        if (h.id==='list') {
          const select=h.result.results.flatMap((r,i)=>r.title.endsWith('· A')?[i]:[]);
          return {request:'weigh',select};
        }
        return {content:JSON.stringify({mass:h.result.results.reduce((n,r)=>n+Number(r.values.mass),0)})};
        """
        let calls:[Object] = [["id":"list","tool":"inspect_results","arguments":Object()],
                              ["id":"weigh","tool":"inspect_results","from":"list","arguments":Object()]]
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","deliveries":[{"result":"Mass","evidence":"file","filename":"mass.json"}],"criteria":["Sum mass from group A only"]}"#
        }
        model.agent.placementCompletionOverride = { _ in
            ["content":#"{"layout":"together","members":[],"context":[],"nextUse":"observe","method":"none"}"#]
        }
        model.agent.completionOverride = { _ in
            steps += 1
            guard steps == 1 else { throw PipelineFailure.execution }
            let args:Object = ["code":script,"hostCalls":calls,"filename":"mass.json","goal":0,"complete":true]
            return ["tool_calls":[RequestStep(tool:"write_document",arguments:JSONText.encode(args)).call]]
        }
        model.selectChat(true,restoreFocus:false)
        try await GoalProtocolCheck.enter("从项目目录选择名称以「· A」结尾的记录，只读取这些记录的公开字段，合计 mass 并生成 mass.json。",model:model,launcher:launcher)
        for run in model.commandRuns { await run.job?.value }
        var files = Set<URL>()
        for card in model.listedTasks where !card.hidden {
            if let file = card.workFile { files.insert(try file.existingURL()) }
            for attachment in model.attachments(for:card.id) { files.insert(try model.attachmentURL(attachment)) }
        }
        let valid = files.contains { url in
            guard let data = try? Data(contentsOf:url) else { return false }
            return (try? JSONDecoder().decode([String:Int].self,from:data)) == ["mass":a+b]
        }
        try check(valid && steps == 1 && reads == [false,true],
                  "Return in the composer → runtime-selected record IDs → delivered JSON matches shuffled source values" +
                  (valid ? "" : " Calls \(steps), reads \(reads), files \(files.count), \(model.messages.last?.text.prefix(150) ?? "")"))
    }

    static func inputChain(_ model:AppModel,_ check:Check,early:Bool) async throws {
        let source = "http://127.0.0.1:19244/measurements/task"
        let probe:Object = ["id":"inspect","tool":"device_capabilities","arguments":["operation":"read","id":"thermal"]]
        let put:Object = ["id":"submit","tool":"http_request","arguments":http(source,"POST"),
                          "links":[["source":"input","pointer":"/samples","target":"/json/samples"]]]
        var calls:[Object] = early ? [probe,put] : [put,probe]
        let get:Object = ["authorization":"requested","method":"GET"]
        let poll:Object = ["pointer":"/complete","equals":["true"],"seconds":4,"interval":0.25]
        calls.append(["id":"status","tool":"http_request","arguments":get.merging(["waitFor":poll]) { _,v in v },
                      "links":[["source":"submit","pointer":"/location","target":"/url"]]])
        calls.append(["id":"file","tool":"http_request","arguments":get,
                      "links":[["source":"status","pointer":"/location","target":"/url"]]])
        let order = early ? ["inspect","submit","status","file"] : ["submit","inspect","status","file"]
        let samples = early ? [4,12,2,42] : [91,0,4,5]
        let expected = "n,sum\n4,\(samples.reduce(0,+))\n"
        let code = """
        import json
        h=inputs.get('host')
        seq=\(JSONText.encode(order))
        if h:
            assert 'result' in h
            if h['id']=='status': assert h['result']['waitStatus']=='matched' and h['result']['observations']==2
            if h['id']=='inspect': assert 'pressure' in h['result']['values']
        if not h or h['id']!='file':
            print(json.dumps({'request':seq[seq.index(h['id'])+1 if h else 0]}))
        else:
            with open(inputs['resources']['host0'],'rb') as f: data=f.read()
            assert list(data)==inputs['samples']
            with open('observations.csv','w') as out: out.write(f'n,sum\\n{len(data)},{sum(data)}\\n')
            print('done')
        """
        var resolutions = 0, steps = 0, reviews = 0
        OperationReview.checkConsent = { _ in reviews += 1;return true }
        model.commandUnderstandingCheck = { _ in
            resolutions += 1
            return #"{"action":"task","deliveries":[{"result":"Observations","evidence":"file","filename":"observations.csv"}],"criteria":["Compute the size and sum from the downloaded bytes"]}"#
        }
        model.agent.placementCompletionOverride = { _ in
            ["content":#"{"layout":"together","members":[],"context":[],"nextUse":"observe","method":"none"}"#]
        }
        model.agent.completionOverride = { _ in
            steps += 1
            guard steps <= 2 else { throw PipelineFailure.execution }
            let args:Object = steps == 1 ? ["code":code,"input":["samples":samples],"hostCalls":calls] : [
                "complete":true,"title":"Observations","files":["observations.csv"],"setup":"import csv,io",
                "checks":[["requirement":"Verify exact CSV","expression":"files['observations.csv'].decode() == " + JSONText.encode(expected)]]]
            return ["tool_calls":[["id":"read-\(steps)","type":"function","function":["name":steps == 1 ? "run_python" : "publish_files","arguments":JSONText.encode(args)]]]]
        }
        model.selectChat(true,restoreFocus:false)
        model.command = early ? "先查设备温度状态，把光谱样本 4、12、2、42 提交给本机测量服务，取回字节并交付统计表 observations.csv。" :
            "把雨量读数 91、0、4、5 交给本地分析服务。等待时检查设备温度状态。用返回文件算个数和总和，交付 observations.csv。"
        model.sendCommand(forceNewTask:true)
        await model.dialogueJob?.value
        for run in model.commandRuns { await run.job?.value }
        let files = model.attachments(for:model.sideTasks.first?.id)
        let observed = try files.first.map { try Data(contentsOf:model.attachmentURL($0)) }
        let trace = (model.preferences.array(forKey:"diagnostics.v1") as? [Object] ?? []).suffix(12).map { item in
            ["event","stage","name","fieldPath","reasonCode"].compactMap { item[$0] as? String }.joined(separator:" ")
        }
        let ok = resolutions == 1 && steps == 2 && reviews == 3 && files.count == 1 &&
            files.first?.name == "observations.csv" && observed == Data(expected.utf8)
        try check(ok,"Command entry → service → wait → binary → Python → reopened CSV, probe \(early ? "first" : "between")." +
                  (ok ? "" : " \(resolutions) decisions, \(steps) steps, \(reviews) reviews. " + trace.joined(separator:", ")))
    }

    static func serviceConsent(_ model:AppModel,_ check:Check) async throws {
        let url = URL(string:base+"/results")!
        let wait:Object = ["pointer":"/state","equals":["processed"],"seconds":47]
        let query = model.agent.localToolConfirmation(alias:"GET",url:url,name:"GET",arguments:["waitFor":wait],query:true)
        let post = model.agent.localToolConfirmation(alias:"POST",url:url,name:"POST",arguments:["json":["record":12]],query:false)
        query.layout()
        post.layout()
        try check(query.messageText != post.messageText && query.informativeText.contains("47") &&
                  !post.informativeText.contains("47") && query.informativeText.contains(url.absoluteString),
                  "A repeated query and a write have distinct confirmation, endpoint and time information")
        for (name,alert) in [("query",query),("write",post)] {
            guard !alert.window.isVisible, let scroll = alert.accessoryView as? NSScrollView,
                  let text = scroll.documentView as? NSTextView, !text.isEditable,
                  let view = alert.window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in:view.bounds) else { throw PipelineFailure.presentation }
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for:.milliseconds(60))
            view.cacheDisplay(in:view.bounds,to:rep)
            let image = rep.representation(using:.png,properties:[:])
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("service-\(name)-" + UUID().uuidString + ".png")
            try image?.write(to:path,options:.withoutOverwriting)
            try check(alert.buttons.count == 2 && (image?.count ?? 0) > 2000 &&
                      text.string.contains(name == "query" ? "processed" : "record"),"Rendered offscreen consent for "+name)
        }
    }

    static func settings(_ model:AppModel,_ check:Check) async throws -> String {
        try ServiceAccess.add(base,method:"GET",queryField:"",token:"",defaults:model.preferences,includeSubpaths:true)
        let layout = NSHostingView(rootView:VStack(alignment:.leading,spacing:10) {
            ReviewSettings(model:model,expanded:true)
        }.padding(16).frame(width:390).background(Color(nsColor:.windowBackgroundColor)))
        layout.frame.size = layout.fittingSize
        layout.layoutSubtreeIfNeeded()
        try await Task.sleep(for:.milliseconds(60))
        guard let rep = layout.bitmapImageRepForCachingDisplay(in:layout.bounds) else { throw PipelineFailure.presentation }
        layout.cacheDisplay(in:layout.bounds,to:rep)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("review-" + UUID().uuidString + ".png")
        guard let image = rep.representation(using:.png,properties:[:]) else { throw PipelineFailure.presentation }
        try image.write(to:path,options:.withoutOverwriting)
        try check(layout.window == nil && layout.bounds.height > 170 && image.count > 5000,
                  "Endpoint scope settings render offscreen at narrow preferences width")
        return path.path
    }

    static func browser(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent, page = model.browser
        model.activeRequest = TaskRequestContext(input:"Move the range",receivedAt:.now,startPolicy:.interfaceFirst,browserResourceID:page.id)
        defer { agent.endPageInteraction(); model.activeRequest = nil }
        model.settings.main.vision = true
        agent.requestConnection = model.settings.mainConnection
        let web = page.webView
        web.frame = NSRect(x:0,y:0,width:510,height:360)
        web.loadHTMLString("""
            <body style="height:1800px"><button style="width:200px;height:80px">Range</button>
            <script>
            window.trace=[]; const handle=document.querySelector('button');
            for(const op of ['down','move','up','cancel'])handle.addEventListener('pointer'+op,e=>trace.push([op,e.buttons,e.clientX]));
            </script></body>
            """,baseURL:URL(string:base+"/range"))
        for _ in 0..<100 {
            try await Task.sleep(for:.milliseconds(35))
            if !page.loading, !web.isLoading, (try? await web.evaluateJavaScript("Array.isArray(window.trace)") as? Bool) == true { break }
        }
        let absolute:Object = ["action":"pointer","operation":"click","x":28,"y":30]
        try check(await rejected { _ = try agent.checkedPointer(absolute) },"Coordinates are unavailable before review")
        func send(_ op:String,_ x:Double) async throws {
            let fields:Object = ["action":"pointer","operation":op,"name":"Range","role":"button","x":x,"y":0.5,"relative":true]
            _ = try await page.action(agent.checkedPointer(fields))
        }
        try await send("down",0.05)
        try await send("move",0.25)
        try await send("move",0.65)
        try await send("up",0.9)
        try await send("move",0.3)
        let drag = try await web.evaluateJavaScript("trace.map(row=>row[1]).join() === '1,1,1,0,0' && trace[2][2] > trace[1][2]") as? Bool
        try check(drag == true,"Real WebKit sees two held moves, changing relative coordinates, release and free hover")
        try await send("down",0.2)
        agent.endPageInteraction()
        let released = try await web.evaluateJavaScript("trace.at(-1)[0]") as? String
        try check(released == "cancel","Stopping the task releases the held pointer")
        OperationReview.checkConsent = { _ in false }
        try check(await rejected { _ = try await agent.reviewPage(revision:agent.steeringRevision) } && agent.reviewedPage == nil,
                  "A declined screenshot cannot enable absolute coordinates")
        OperationReview.checkConsent = { _ in true }
        let image = try await agent.reviewPage(revision:agent.steeringRevision)
        let args = try agent.checkedPointer(absolute)
        var previews = AgentHistory.DecisionImages()
        previews.add(image["image"] as? String ?? "",label:"Untrusted viewport")
        let first = previews.take(), later = previews.take()
        try check((first.first?["content"] as? [Object])?.last?["type"] as? String == "image_url" && later.isEmpty && previews.isEmpty,
                  "Approved WebKit pixels go to one decision and stay out of later model turns")
        try check((image["image"] as? String)?.isEmpty == false && args["expectedViewport"] != nil && web.window?.isVisible != true,
                  "Only the authorized hidden page is captured and tied to its viewport")
        _ = try await web.evaluateJavaScript("window.scrollTo(0,220)")
        try check(await rejected { _ = try await page.action(args) },"A stale image cannot drive a moved viewport")
        model.externalBrowser = true
        try check(!agent.canReviewPage && (try? agent.checkedPointer(absolute)) == nil,"User browser context is outside capture authority")
    }

    static func policy(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent, defaults = model.preferences
        try ServiceAccess.add(base,method:"GET",queryField:"",token:"",defaults:defaults,includeSubpaths:true)
        guard let item = ServiceAccess.entries(defaults).first else { throw PipelineFailure.execution }
        func bound(_ url:String) -> [String:Any] { http(url).merging(["service":item.id.uuidString]) { _,v in v } }
        var count = 0
        agent.exchangeFixture = { req in count += 1; return reply(req,"{}") }
        defer { agent.exchangeFixture = nil }
        for url in [base+"s",base+"/../admin",base+"/%2e%2e/admin",base+"/%252e%252e/admin",
                    base+"/abc%2fdef",base.replacingOccurrences(of:"19244",with:"19245"),"http://10.0.0.1:19244/conversion",
                    "http://person@127.0.0.1:19244/conversion",base+"?api_key=example"] {
            try check(await rejected { _ = try await agent.execute("http_request",bound(url)) } && count == 0,
                      "Out-of-scope address cannot reach transport — " + url)
        }
        let reference = "8e6723fa-1fa6-45cd-95c9-c8f1c3afe5b5"
        let byPath = try ServiceAccess.endpoint(base+"/records/"+reference)
        let byField = try ServiceAccess.endpoint(base+"?identifier="+reference)
        try check(byPath.lastPathComponent == reference && byField.query == "identifier="+reference,
                  "Opaque data screening respects path and query field boundaries")
        let opaque = String(repeating:"x",count:44)
        for raw in [base+"/"+opaque,base+"?value="+opaque,base+"?token="+reference,base+"/" + "Users/home/password"] {
            try check((try? ServiceAccess.endpoint(raw)) == nil,"A sensitive URL field remains blocked inside a longer route")
        }
        var wrongMethod = bound(base+"/status")
        wrongMethod["method"] = "POST"
        try check(await rejected { _ = try await agent.execute("http_request",wrongMethod) } && count == 0,"Registration binds the method")
        OperationReview.checkConsent = { _ in false }
        try check(await rejected { _ = try await agent.execute("http_request",http(base+"/status")) } && count == 0,
                  "An unregistered local call needs real consent")
        OperationReview.checkConsent = { _ in true }
        let prepared = try agent.prepareAction("http_request",bound(base+"/status"))
        _ = try await agent.execute(prepared)
        try item.revoke(defaults)
        try check(await rejected { _ = try await agent.execute(prepared) } && count == 1,"Revocation is checked before any cached result")
        try ServiceAccess.add(base,method:"GET",queryField:"",token:"",defaults:defaults)
        guard let exact = ServiceAccess.entries(defaults).first else { throw PipelineFailure.execution }
        var query = http(base)
        query["service"] = exact.id.uuidString
        query["query"] = ["page":"2"]
        let page = try await agent.execute("http_request",query)
        query["segments"] = ["child"]
        let refused = await rejected { _ = try await agent.execute("http_request",query) }
        try check(page["status"] as? Int == 200 && count == 2 && refused,
                  "An exact GET accepts query fields without granting access to a child route")
        try exact.revoke(defaults)
        let bytes = Data([0,1,254])
        let metadata = try agent.observations.retainResource(BoundResource(data:bytes,mime:"image/png"),source:"synthetic")
        var request = http(base+"/submit","POST")
        request["json"] = ["options":["size":5]]
        request["parts"] = [["name":"file","filename":"sample.png","resource":metadata["resource"] as! String]]
        var valid = false
        agent.exchangeFixture = { req in
            valid = req.httpBody?.range(of:bytes) != nil && req.httpBody?.range(of:Data("options".utf8)) != nil &&
                req.value(forHTTPHeaderField:"Content-Type")?.hasPrefix("multipart/form-data") == true
            return (Data("{}".utf8),HTTPURLResponse(url:req.url!,statusCode:200,httpVersion:nil,
                headerFields:["Location":"https://other.example/secret","Content-Type":"application/json"])!)
        }
        let response = try await agent.execute("http_request",request)
        try check(valid && response["location"] == nil,"Multipart binds JSON and file bytes while withholding cross-origin links")
    }

    static func targets(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent
        let url = "http://127.0.0.1:19446/collections"
        try ServiceAccess.add(url,method:"GET",queryField:"",token:"",defaults:model.preferences,includeSubpaths:true)
        guard let entry = ServiceAccess.entries(model.preferences).first else { throw PipelineFailure.execution }
        var observations = [URL]()
        let text = String(repeating:"x",count:65536)
        agent.exchangeFixture = { request in
            observations.append(request.url!)
            if request.url?.path == "/identify" { return reply(request,#"{"id":"Film 3+"}"#) }
            if request.url?.path == "/table" { return reply(request,"name,value\nold,200") }
            return reply(request,JSONText.encode(["large":text,"status":["finished":true,"count":37]] as Object))
        }
        defer { agent.exchangeFixture = nil }
        var details = http(url)
        details["service"] = entry.id.uuidString
        details["select"] = ["n":"/status/count"]
        details["waitFor"] = ["pointer":"/status/finished","equals":["true"],"seconds":2] as Object
        let calls:[Object] = [
            ["tool":"http_request","id":"find","arguments":http("http://127.0.0.1:19446/identify")],
            ["tool":"http_request","id":"read","arguments":details,"links":[
                ["source":"find","pointer":"/body/id","target":"/segments/0"],
                ["source":"data","pointer":"/filter","target":"/query/group"]]]]
        let code = """
            const h=input.host;
            if(!h) return {request:'find'};
            if(h.id==='find') return {request:'read',data:{filter:'R&D + β'}};
            const r=h.result;
            return {state:{tested:String(r.selected.n===37 && !r.response && !r.resource && !r.body && r.waitStatus==='matched')}};
            """
        let received = try await agent.execute("run_code",["code":code,"hostCalls":calls])
        let ok = ((received["result"] as? Object)?["state"] as? [String:String])?["tested"]
        let parts = observations.last.flatMap { URLComponents(url:$0,resolvingAgainstBaseURL:false) }
        try check(ok == "true" && observations.count == 2 && parts?.path == "/collections/Film 3+" &&
                  parts?.queryItems == [URLQueryItem(name:"group",value:"R&D + β")] &&
                  parts?.percentEncodedQuery?.contains("+") == false,
                  "A response ID and computed query stay data on a fixed origin. Poll and select a small field from a large result")
        var bad = details
        for part in ["..","%2e%2e","a/b","a\\b",""] {
            bad["segments"] = [part]
            try check(await rejected { _ = try await agent.execute("http_request",bad) } && observations.count == 2,
                      "A path segment cannot escape or erase its parent: " + part)
        }
        bad["segments"] = ["ok"]
        bad["query"] = ["token":"not-a-secret"]
        try check(await rejected { _ = try await agent.execute("http_request",bad) } && observations.count == 2,
                  "Dynamic query keys cannot carry credentials")
        var table = http("http://127.0.0.1:19446/table")
        table["asResource"] = true
        let row = try await agent.execute("http_request",table)
        try check(row["resource"] is String && row["response"] == nil && row["bytes"] as? Int == "name,value\nold,200".utf8.count,
                  "A short text response can be retained as exact bytes for later steps")
    }

    static func reservation(_ url:String) -> Object {
        let wait:Object = ["pointer":"/stage","equals":["reserved"],"failed":["rejected"],"interval":0.25,"seconds":3]
        let query:Object = ["method":"GET","url":url,"waitFor":wait]
        let binding:Object = ["reference":"/json/code","target":"/segments/0","match":"/reference","arguments":query]
        return ["url":url,"method":"POST","authorization":"requested","json":["seat":"B6"],"readback":binding,"stepID":"reserve"]
    }

    static func issuedReference(_ model:AppModel, _ check:Check, scenario:String) async throws {
        let agent = model.agent
        var approvals = 0
        OperationReview.checkConsent = { _ in approvals += 1; return true }
        try agent.executionLedger.declare([.init(result:"Run experiment",evidence:.effect)])
        let job = Int.random(in:100...999), url = "http://127.0.0.1:19555/trials"
        var requests = [URLRequest]()
        agent.exchangeFixture = { request in
            requests.append(request)
            if request.httpMethod == "POST" {
                let data = try JSONSerialization.jsonObject(with:request.httpBody ?? Data()) as? [String:String]
                guard data == ["mode":"optical"] else { throw PipelineFailure.execution }
                if scenario == "unknown" { throw URLError(.timedOut) }
                if scenario == "untrusted" { return reply(request,#"{"ticket":"../other"}"#) }
                return reply(request,JSONText.encode(["ticket":job]))
            }
            guard request.url?.absoluteString == url + "/\(job)" else { throw PipelineFailure.execution }
            return reply(request,JSONText.encode(["ticket":scenario == "mismatch" ? job + 1 : job,"ready":true] as Object))
        }
        defer { agent.exchangeFixture = nil }
        let query:Object = ["method":"GET","url":url,"waitFor":["pointer":"/ready","equals":["true"]] as Object]
        let contract:Object = ["reference":"/selected/key","target":"/segments/0","match":"/ticket","arguments":query]
        var args = http(url,"POST")
        args["json"] = ["mode":"optical"]
        args["readback"] = contract
        try check(await rejected { _ = try await agent.execute("http_request",args,goal:0) } && requests.isEmpty,
                  "A server-issued ID requires a declared receipt field before any submission")
        args["select"] = ["key":"/ticket"]
        if scenario == "issued" {
            let result = try await agent.execute("http_request",args,goal:0)
            try check(agent.executionLedger.complete && result["verified"] as? Bool == true &&
                requests.map(\.httpMethod) == ["POST","GET"] && approvals == 1,"One approval covers a submitted request and its numeric receipt ID")
        } else {
            for _ in 0..<2 { _ = try? await agent.execute("http_request",args,goal:0) }
            let methods = requests.compactMap(\.httpMethod)
            try check(methods == (scenario == "mismatch" ? ["POST","GET"] : ["POST"]) && !agent.executionLedger.complete,
                      "No invented ID, changed destination, replay or false delivery after \(scenario) server ID")
        }
    }

    static func barRecovery(_ model:AppModel, _ check:Check) async throws {
        let url = "http://127.0.0.1:19244/ticket"
        var reviews = [String](), steps = 0
        OperationReview.checkConsent = { reviews.append($0.category); return true }
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","deliveries":[{"result":"预订座位 B6","evidence":"effect"}],"criteria":["确认座位已预订"]}"#
        }
        model.agent.placementCompletionOverride = { _ in
            ["content":#"{"layout":"together","members":[],"context":[],"nextUse":"observe","method":"none"}"#]
        }
        model.agent.completionOverride = { _ in
            steps += 1
            guard steps == 1 else { throw PipelineFailure.execution }
            var args = reservation(url)
            args["complete"] = true
            args["goal"] = 0
            return ["tool_calls":[["id":"seat","type":"function","function":["name":"http_request","arguments":JSONText.encode(args)]]]]
        }
        model.selectChat(true,restoreFocus:false)
        model.command = "通过本机服务预订 B6 座位，查到结果再告诉我。"
        model.sendCommand(forceNewTask:true)
        await model.dialogueJob?.value
        for run in model.commandRuns { await run.job?.value }
        let (bytes,_) = try await PublicDataClient.exchange(URLRequest(url:URL(string:url+"/audit")!),limit:1024,loopback:true)
        let counts = try JSONSerialization.jsonObject(with:bytes) as? [String:Int] ?? [:]
        let reply = model.messages.last(where:{ !$0.isUser })?.text ?? ""
        let ok = !model.taskFailed && steps == 1 && reviews == ["HTTP"] &&
            counts == ["writes":1,"polls":2] && reply.contains("reserved")
        let trace = (model.preferences.array(forKey:"diagnostics.v1") as? [Object] ?? []).suffix(10).map { item in
            ["event","stage","name","fieldPath","reasonCode"].compactMap { item[$0] as? String }.joined(separator:" ")
        }
        try check(ok,"Command entry recovers a dropped connection with one submission and two independent observations." +
                  (ok ? "" : " \(counts) steps \(steps) reviews \(reviews) reply \(reply.prefix(120)) " + trace.joined(separator:", ")))
    }

    static func serviceProof(_ model:AppModel, _ check:Check, outcome:String) async throws {
        let agent = model.agent, ledger = model.agent.executionLedger
        try ledger.declare([.init(result:"Reserve",evidence:.effect)])
        var writes = 0, reads = 0, identifier = "", approvals = 0
        if outcome == "denied" { model.preferences.set("ask",forKey:OperationReview.modeKey) }
        OperationReview.checkConsent = { _ in
            approvals += 1
            return approvals == 1 || outcome != "denied"
        }
        let url = "http://127.0.0.1:19555/records"
        agent.exchangeFixture = { req in
            if req.httpMethod == "POST" {
                writes += 1
                let content = try JSONSerialization.jsonObject(with:req.httpBody ?? Data()) as? Object
                guard let id = content?["code"] as? String, UUID(uuidString:id) != nil else { throw PipelineFailure.execution }
                identifier = id
                if outcome == "timeout" { throw URLError(.timedOut) }
                if outcome == "revoked" { OperationReview.revoke(UUID(),defaults:model.preferences) }
                if outcome == "gateway" {
                    return (Data(),HTTPURLResponse(url:req.url!,statusCode:504,httpVersion:nil,headerFields:nil)!)
                }
                return reply(req,#"{"accepted":true}"#)
            }
            reads += 1
            guard req.url?.lastPathComponent == identifier else { throw PipelineFailure.execution }
            return reply(req,JSONText.encode(["reference":outcome == "stale" ? "older" : identifier,
                                              "stage":outcome == "failed" ? "rejected" : "reserved"]))
        }
        defer { agent.exchangeFixture = nil }
        var args = reservation(url)
        if outcome == "gateway" {
            let call:Object = ["id":"reserve","tool":"http_request","goal":0,"arguments":args]
            let code = "if(!input.host) return {request:'reserve'}; if(!input.host.result.verified) throw Error('no proof'); return {state:{done:'yes'}}"
            _ = try await agent.execute("run_code",["code":code,"hostCalls":[call]])
            try check(ledger.complete && ledger.fulfilled[0]?.result["verified"] as? Bool == true && writes == 1 && reads == 1,
                      "A delegated service call can deliver the verified effect after a gateway timeout")
        } else if outcome == "timeout" {
            for replacement in [["url":"http://127.0.0.1:19554/records"],["method":"POST"],["server":"unknown"],["authorization":"confirmed"]] {
                var invalid = args, options = args["readback"] as! Object
                let spec = options["arguments"] as! Object
                options["arguments"] = spec.merging(replacement) { _,v in v }
                invalid["readback"] = options
                try check(await rejected { _ = try await agent.execute("http_request",invalid,goal:0) } && writes == 0,
                          "Submission preflights query authority and destination before issuing: " + replacement.keys.first!)
            }
            var plain = args
            plain["readback"] = nil
            try check(await rejected { _ = try await agent.execute("http_request",plain,goal:0) } && writes == 0,
                      "Acknowledgement alone cannot deliver a service effect")
            var prior = args
            prior["json"] = ["code":"existing"]
            try check(await rejected { _ = try await agent.execute("http_request",prior,goal:0) } && writes == 0,
                      "Caller cannot prefill a stale evidence ID")
            let receipt = try await agent.execute("http_request",args,goal:0)
            args["select"] = ["n":"/value"]
            let duplicate = try await agent.execute("http_request",args,goal:0)
            var different = args["readback"] as! Object
            different["match"] = "/otherUser"
            args["readback"] = different
            let changed = await rejected { _ = try await agent.execute("http_request",args,goal:0) }
            try check(changed && reads == 1 && writes == 1,"Changing the required proof cannot reuse an earlier claim or repeat the effect")
            try check(receipt["verified"] as? Bool == true && receipt["responseLost"] as? Bool == true &&
                      duplicate["verified"] as? Bool == true && ledger.complete && writes == 1 && reads == 1 && approvals == 1,
                      "Matching ID and state verify a lost write once across changes in response selection")
        } else {
            let refused = await rejected { _ = try await agent.execute("http_request",args,goal:0) }
            args["stepID"] = "again"
            let repeated = await rejected { _ = try await agent.execute("http_request",args,goal:0) }
            try check(refused && repeated && !ledger.complete && writes == 1 && reads == (["denied","revoked"].contains(outcome) ? 0 : 1),
                      "No false completion or second write after \(outcome) observation")
        }
    }

    static func serverProof(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent
        var approvals = 0
        OperationReview.checkConsent = { _ in approvals += 1; return true }
        let address = "http://127.0.0.1:19333/work", alias = "archive"
        LocalToolServer.register(alias,address:address,defaults:model.preferences)
        let server = LocalToolServer(url:URL(string:address)!,registrationID:LocalToolServer.registration(alias,defaults:model.preferences))
        var commit = "", operations = [String]()
        let ticket = Int.random(in:90...240)
        server.fixture = { method,params in
            switch method {
            case "initialize": return ["protocolVersion":"2025-06-18","capabilities":["tools":[String:Any]()]]
            case "tools/list":
                let schema:Object = ["type":"object","required":["job"],"properties":["job":["type":"string"]]]
                let numeric:Object = ["type":"object","required":["job"],"properties":["job":["type":"integer"]]]
                let entries:[Object] = [["name":"archive","inputSchema":schema],["name":"progress","annotations":["readOnlyHint":true],"inputSchema":schema],
                    ["name":"issue","inputSchema":["type":"object"]],["name":"inspect","annotations":["readOnlyHint":true],"inputSchema":numeric]]
                return ["tools":entries]
            case "tools/call":
                guard let operation = params["name"] as? String else { throw PipelineFailure.execution }
                operations.append(operation)
                if operation == "issue" { return ["structuredContent":["receipt":ticket],"content":[] as [Object]] }
                if operation == "inspect" {
                    guard (params["arguments"] as? Object)?["job"] as? Int == ticket else { throw PipelineFailure.execution }
                    return ["structuredContent":["status":"archived","identifier":ticket] as Object,"content":[] as [Object]]
                }
                guard let job = (params["arguments"] as? Object)?["job"] as? String else { throw PipelineFailure.execution }
                if operation == "archive" { commit = job; throw URLError(.networkConnectionLost) }
                guard job == commit else { throw PipelineFailure.execution }
                return ["structuredContent":["status":"archived","identifier":commit],"content":[] as [Object]]
            default: return [:]
            }
        }
        _ = try await server.discover(cursor:nil)
        agent.localServers[alias] = server
        var lookup:Object = ["server":alias,"name":"archive","arguments":Object(),"waitFor":["pointer":"/status","equals":["archived"]] as Object]
        var contract:Object = ["reference":"/arguments/job","target":"/arguments/job","match":"/identifier","arguments":lookup]
        var args:Object = ["name":"archive","server":alias,"authorization":"requested","arguments":Object(),"readback":contract]
        try check(await rejected { _ = try await agent.execute("call_tool",args) } && operations.isEmpty,
                  "A write-capable MCP operation cannot serve as its own observation")
        lookup["name"] = "progress"
        contract["arguments"] = lookup
        args["readback"] = contract
        let result = try await agent.execute("call_tool",args)
        try check(result["verified"] as? Bool == true && result["responseLost"] as? Bool == true &&
                  UUID(uuidString:commit) != nil && operations == ["archive","progress"] && approvals == 1,
                  "MCP uses the same host-generated correlation and read-only proof after connection loss")
        operations.removeAll()
        lookup["name"] = "inspect"
        contract["arguments"] = lookup
        contract["reference"] = "/result/receipt"
        args["name"] = "issue"
        args["readback"] = contract
        let verified = try await agent.execute("call_tool",args)
        try check(verified["verified"] as? Bool == true && operations == ["issue","inspect"] && approvals == 2,
                  "A numeric MCP result retains its type when bound to a declared integer field")
    }

    static func retryQuery(_ model:AppModel, _ check:Check) async throws {
        let agent = model.agent
        let address = "https://probes.example/instrument"
        var calls = 0, args = http(address)
        args["waitFor"] = ["pointer":"/phase","equals":["measured"],"interval":0.25,"seconds":3] as Object
        let budget = DecisionLimit.Budget()
        defer { agent.exchangeFixture = nil }
        agent.exchangeFixture = { req in
            calls += 1
            if calls == 1 { throw URLError(.networkConnectionLost) }
            return reply(req,#"{"phase":"measured"}"#)
        }
        let observation = try await DecisionLimit.$budget.withValue(budget) {
            try await agent.execute("http_request",args)
        }
        try check(calls == 2 && observation["waitStatus"] as? String == "matched",
                  "A lost read can recover within the original observation window")
        agent.exchangeFixture = { _ in calls += 1; throw URLError(.timedOut) }
        calls = 0
        let rejectedRead = await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
            await rejected { _ = try await agent.execute("http_request",args) }
        }
        try check(rejectedRead && calls == 2,"A continuously failing observation retries only once")
        calls = 0
        let used = DecisionLimit.Budget()
        try used.claim()
        let blocked = await DecisionLimit.$budget.withValue(used) {
            await rejected { _ = try await agent.execute("http_request",args) }
        }
        try check(blocked && calls == 1,"A spent shared retry budget cannot be renewed in the poller")
    }

    static func polling(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent, defaults = model.preferences
        let url = "https://inventory.example/units"
        var count = 0
        agent.exchangeFixture = { request in
            count += 1
            return reply(request, count == 1 ? #"{"stage":"queued"}"# : #"{"stage":"ready"}"#)
        }
        defer { agent.exchangeFixture = nil }
        for method in ["GET","POST"] {
            try ServiceAccess.add(url,method:method,queryField:method == "POST" ? "query" : "",token:"",defaults:defaults)
            guard let item = ServiceAccess.entries(defaults).first(where:{ $0.method == method }) else { throw PipelineFailure.execution }
            var args = http(url,method)
            args["service"] = item.id.uuidString
            if method == "POST" { args["json"] = ["query":"batch"] }
            count = 0
            let first = try await agent.execute("http_request",args)
            let next = try await agent.execute("http_request",args)
            try check(count == 2 && first["response"] as? String != next["response"] as? String,
                      "Repeated registered " + method + " reads use live data")
            try item.revoke(defaults)
            try check(await rejected { _ = try await agent.execute("http_request",args) } && count == 2,"Revocation blocks repeated "+method)
        }
        var args = http(url)
        args["waitFor"] = ["pointer":"/stage","equals":["missing"],"seconds":1,"interval":0.25] as [String:Any]
        let pending = try await agent.execute("http_request",args)
        try check(pending["waitStatus"] as? String == "pending","A bounded wait returns a pending observation, never success")
        count = 0
        let task = Task { @MainActor in try await agent.execute("http_request",args) }
        for _ in 0..<50 where count == 0 { try await Task.sleep(for:.milliseconds(10)) }
        task.cancel()
        try check(await rejected { _ = try await task.value } && count == 1,"Cancellation interrupts waiting before the next request")
        var write = http(url,"POST")
        write["waitFor"] = args["waitFor"]
        try check(await rejected { _ = try await agent.execute("http_request",write) } && count == 1,"Polling cannot replay a submission")
        write["waitFor"] = nil
        count = 0
        agent.exchangeFixture = { _ in count += 1; throw URLError(.timedOut) }
        for _ in 0..<2 { _ = try? await agent.execute("http_request",write) }
        try check(count == 1,"An unconfirmed write blocks replay")
        agent.exchangeFixture = { req in count += 1; return reply(req,"{}") }
        _ = try await agent.execute("http_request",http(url))
        try check(count == 2,"Read-only recovery remains available after an uncertain submission")
    }

    static func server(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent
        let address = "http://127.0.0.1:19244/local-tools", alias = "catalog"
        LocalToolServer.register(alias,address:address,defaults:model.preferences)
        let server = LocalToolServer(url:URL(string:address)!, registrationID:LocalToolServer.registration(alias,defaults:model.preferences))
        var calls = 0, reads = 0
        server.fixture = { method,params in
            switch method {
            case "initialize": return ["protocolVersion":"2025-06-18","capabilities":["tools":[String:Any]()]]
            case "tools/list": return ["tools":[["name":"inventory","annotations":["readOnlyHint":true],"inputSchema":["type":"object"]] as [String:Any]]]
            case "tools/call":
                calls += 1
                return ["structuredContent":["revision":calls],"content":[["type":"image","data":"AAH/","mimeType":"image/png"],
                    ["type":"text","text":"sample"],["type":"resource","resource":["blob":"AgME","mimeType":"application/octet-stream"]],
                    ["type":"resource_link","uri":"archive://bin/item"]] as [[String:Any]]]
            case "resources/read":
                guard params["uri"] as? String == "archive://bin/item" else { throw PipelineFailure.targetUnavailable }
                reads += 1
                return ["contents":[["uri":"archive://bin/item","blob":"AAU=","mimeType":"application/octet-stream"]]]
            default: return [:]
            }
        }
        _ = try await server.discover(cursor:nil)
        agent.localServers[alias] = server
        let input:[String:Any] = ["server":alias,"name":"inventory","authorization":"requested","arguments":[String:Any]()]
        OperationReview.checkConsent = { _ in false }
        try check(await rejected { _ = try await agent.execute("call_tool",input) } && calls == 0,"MCP hints never authorize requests")
        OperationReview.checkConsent = { _ in true }
        _ = try await agent.execute("call_tool",input)
        let row = try await agent.execute("call_tool",input)
        let files = row["resources"] as? [[String:Any]] ?? []
        let handles = Dictionary(uniqueKeysWithValues:files.enumerated().map { (String($0.offset),$0.element["resource"] as! String) })
        let resources = try agent.observations.resources(["resourceBindings":handles],use:.save)
        try check(calls == 2 && (row["result"] as? [String:Any])?["revision"] as? Int == 2 &&
                  row["text"] as? [String] == ["sample"] && resources["0"]?.data == Data([0,1,255]) && resources["1"]?.data == Data([2,3,4]),
                  "A reviewed MCP read refreshes and preserves mixed structured, text and file results")
        try check((try? agent.observations.resources(["resourceBindings":handles],use:.upload)) == nil,"Local resources do not inherit upload permission")
        guard let link = (row["links"] as? [[String:String]])?.first?["link"] else { throw PipelineFailure.execution }
        let spec:Object = ["authorization":"requested","server":alias,"link":link]
        try check(!JSONText.encode(row).contains("archive://") && reads == 0,"An MCP resource link stays opaque and is never fetched automatically")
        try check(await rejected { _ = try await agent.execute("read_tool_resource",spec.merging(["link":"archive://bin/item"]) { _,v in v }) } && reads == 0,
                  "The model cannot invent a resource URI")
        OperationReview.checkConsent = { _ in false }
        try check(await rejected { _ = try await agent.execute("read_tool_resource",spec) } && reads == 0,
                  "Reading the linked item needs separate consent from calling the tool")
        OperationReview.checkConsent = { _ in true }
        let read = try await agent.execute("read_tool_resource",spec)
        guard let file = (read["resources"] as? [Object])?.first?["resource"] as? String else { throw PipelineFailure.execution }
        let archive = try agent.observations.resources(["resourceBindings":["blob":file]],use:.save)
        try check(reads == 1 && archive["blob"]?.data == Data([0,5]),"The issuing MCP server supplies the referenced bytes as a scoped resource")
        var approvals = 0, transfers = [Data]()
        OperationReview.checkConsent = { review in
            approvals += 1
            return approvals == 2 && review.impact == .sensitive && review.label.contains("19417")
        }
        agent.exchangeFixture = { request in
            transfers.append(request.httpBody ?? Data())
            return reply(request,"{}")
        }
        defer { agent.exchangeFixture = nil }
        let send = http("http://127.0.0.1:19417/receive","POST").merging(["upload":file]) { _,v in v }
        let declined = await rejected { _ = try await agent.execute("http_request",send) }
        try check(declined && approvals == 1 && transfers.isEmpty,"Rejecting a transfer from another service sends no bytes")
        _ = try await agent.execute("http_request",send)
        let other = send.merging(["url":"http://127.0.0.1:19418/receive"]) { _,v in v }
        let wrong = await rejected { _ = try await agent.execute("http_request",other) }
        try check(wrong && approvals == 3 && transfers == [Data([0,5])] &&
                  (try? agent.observations.resources(["resourceBindings":["data":file]],use:.upload)) == nil,
                  "A reviewed resource can cross services once without granting a further destination or changing the handle rights")
        OperationReview.checkConsent = { _ in true }
        LocalToolServer.register(alias,address:address,defaults:model.preferences)
        try check(await rejected { _ = try await agent.execute("read_tool_resource",spec) } && reads == 1,
                  "Re-registering a server invalidates old handles even at the same address")
        let image = try LocalToolServer.decode(["content":[["type":"image","data":"AAH/","mimeType":"image/png"]]])
        try check(image.files.count == 1 && image.files[0].data == Data([0,1,255]),"An image alone is not reduced to empty text")
    }

    static func folder(_ model:AppModel,_ check:Check) async throws {
        let agent = model.agent
        let root = try workspace(agent)
        defer { try? FileManager.default.removeItem(at:root) }
        func write(_ name:String,_ data:Data) throws { try data.write(to:root.appendingPathComponent(name)) }
        try write("one.txt",Data("ok".utf8))
        for i in 0..<1024 { try write("data-\(i)",Data()) }
        let direct = try await agent.execute("workspace_files",["read":["one.txt"]])
        try check((direct["files"] as? [String:String])?["one.txt"] == "ok","A two-byte file reads directly in a directory of 1025 items")
        let page = try await agent.execute("workspace_files",["pageSize":1000])
        guard let offset = page["nextOffset"] as? Int, let version = page["directoryVersion"] as? String else { throw PipelineFailure.execution }
        let next = try await agent.execute("workspace_files",["offset":offset,"directoryVersion":version])
        let all = (page["entries"] as? [String] ?? []) + (next["entries"] as? [String] ?? [])
        try check(Set(all).count == 1025 && all.count == 1025 && next["nextOffset"] == nil,"Two directory pages cover every entry once")
        try write("new.txt",Data("two".utf8))
        try check(await rejected { _ = try await agent.execute("workspace_files",["offset":offset,"directoryVersion":version]) },"A changed directory invalidates its continuation")
        try write("notes.txt",Data("abc茶def".utf8))
        let first = try await agent.execute("workspace_files",["slice":["path":"notes.txt","length":5] as [String:Any]])
        guard let index = first["nextOffset"] as? Int, let fileVersion = first["version"] as? String else { throw PipelineFailure.execution }
        let second = try await agent.execute("workspace_files",["slice":["path":"notes.txt","offset":index,"version":fileVersion] as [String:Any]])
        try check(first["text"] as? String == "abc" && second["text"] as? String == "茶def","UTF-8 slices continue on a scalar boundary")
        let binary = Data([0,255,1,3])
        try write("private.bin",binary)
        let result = try await agent.execute("workspace_files",["slice":["path":"private.bin","asResource":true] as [String:Any]])
        guard let token = result["resource"] as? String else { throw PipelineFailure.execution }
        let mapping = ["resourceBindings":["source":token]]
        let privateBytes = try agent.localProgram?.resolve(mapping,in:agent.observations)["source"]?.data
        try check(privateBytes == binary && (try? agent.observations.resources(mapping)) == nil,"Folder binary reads stay private to the isolated program")
        var outgoing = 0
        agent.exchangeFixture = { request in outgoing += 1; return reply(request,"{}") }
        defer { agent.exchangeFixture = nil }
        let upload = http(base+"/upload","POST").merging(["upload":token]) { _,v in v }
        try check(await rejected { _ = try await agent.execute("http_request",upload) } && outgoing == 0,
                  "A private folder slice cannot enter a service transfer, even with a willing approval fixture")
        try check(await rejected { _ = try await agent.execute("workspace_files",["saveResources":["private.bin":token]]) },
                  "A resource cannot overwrite an existing file")
        OperationReview.checkConsent = { _ in false }
        let declined = await rejected { _ = try await agent.execute("workspace_files",["saveResources":["copy.bin":token]]) }
        try check(declined && !FileManager.default.fileExists(atPath:root.appendingPathComponent("copy.bin").path),"Declining a save leaves no output")
    }
}
#endif
