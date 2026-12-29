import AppKit
import WebKit

@MainActor
enum ProjectBoundaryCheck {
    static func composition(in model: AppModel) async throws -> [String] {
        let agent = model.agent
        agent.nativeRequestActive = true
        agent.currentRequest = "Show the first result after comparing both samples"
        var checks = [String](), failures = [String]()
        func check(_ ok: Bool, _ description: String) {
            if ok { checks.append(description) } else { failures.append(description) }
        }
        let first = try await agent.execute("run_code", ["code":"return {state:{count:17}}"])
        _ = try await agent.execute("run_code", ["code":"return {state:{count:92}}"])
        guard let handle = first["run_id"] as? String else { throw PipelineFailure.execution }
        var card: [String:Any] = ["title":"Count", "state":["count":"0"], "run_id":handle,
            "form":["outputs":[["key":"count","label":"Total"]],"compactKey":"count"] as [String:Any]]
        do {
            _ = try await agent.execute("present_ui", card)
            let saved = model.sideTasks.first { $0.id == agent.activeTaskID }
            check(saved?.state["count"] == "17", "The explicit calculation survives an unrelated later run")
        } catch { failures.append("Earlier calculation rejected: " + error.localizedDescription) }
        let external = RequestObservations.Calculation(result:["count":41], sourceValues:nil, sourceNotes:"service")
        try agent.observations.retainCalculation(external)
        for invalid in [UUID().uuidString, external.id] {
            card["run_id"] = invalid
            do {
                _ = try await agent.execute("present_ui", card)
                failures.append("Unverified UI calculation accepted")
            } catch let error as ToolArgumentError {
                check(error.path == "$.run_id", "Unknown or external result handles cannot seed UI state directly")
            }
        }

        let id = agent.activeTaskID
        agent.focusedEdit = ProjectEdit(id, in:model.work)
        LocalToolServer.register("catalog", address:"http://127.0.0.1:32451/mcp", defaults:model.preferences)
        let endpoint = "https://example.org/catalog"
        #if DEBUG
        var methods = [String]()
        agent.exchangeFixture = { request in
            methods.append(request.httpMethod ?? "")
            return (Data("sample".utf8), HTTPURLResponse(url:request.url!, statusCode:200, httpVersion:nil,
                headerFields:["Content-Type":"text/plain"])!)
        }
        #endif
        let loaded = try await agent.execute("load_tools", ["family":"http_request"])
        let menu = agent.modelMenu(agent.offeredTools(for:agent.requestIntent)).compactMap { $0["function"] as? [String:Any] }
        let http = menu.first { $0["name"] as? String == "http_request" }
        let params = http?["parameters"] as? [String:Any]
        let fields = params?["properties"] as? [String:[String:Any]]
        check(menu.contains { $0["name"] as? String == "discover_tools" } &&
              fields?["method"]?["enum"] as? [String] == ["GET"] && fields?["service"] == nil &&
              (loaded["tools"] as? [String])?.contains("http_request") == true,
              "A scoped edit exposes available read capabilities through discovery")
        let servers = try? await agent.execute("discover_tools", [:])
        check(servers?["servers"] as? [String] == ["catalog"], "Configured services can be inspected during an edit")
        let get = ["method":"GET","url":endpoint,"authorization":"requested"]
        _ = try agent.prepareAction("http_request",get)
        #if DEBUG
        let data = try? await agent.execute("http_request", get)
        check(data?["response"] as? String == "sample" && methods == ["GET"], "Public reads can supply an edit")
        #endif
        for args in [["method":"POST","url":endpoint,"authorization":"requested"],
                     ["method":"GET","url":endpoint,"service":"other","authorization":"requested"]] {
            try ToolContract.validate("http_request", args)
            check((try? agent.prepareAction("http_request",args)) == nil, "Edit scope excludes external effects and credentials")
        }
        check((try? agent.prepareAction("write_document",["filename":"other.txt","code":"return {content:'x'}"])) == nil,
              "An edit does not grant a separate file write")
        agent.focusedEdit = nil
        model.activeRequest = TaskRequestContext(input:"Explain the missing source",receivedAt:.now,
            startPolicy:.interfaceFirst,browserResourceID:UUID())
        let question = try? await agent.execute("finish", ["outcome":"needs_input","reply":"Which source?",
            "options":[["title":"Public archive","detail":"Use the public archive."]]])
        check(question?["status"] as? String == "needs_clarification", "Clarification survives a missing page")
        let page = try? await agent.execute("finish", ["outcome":"page_ready"])
        check(page == nil, "A missing page cannot certify a page delivery")
        do {
            _ = try await agent.execute("finish", ["outcome":"blocked","reply":"The archive is unavailable."])
            failures.append("A blocker was treated as success")
        } catch let blocker as TaskBlocker {
            check(blocker.reason == "The archive is unavailable.", "A missing page preserves the original blocker")
        }
        if let local = model.sideTasks.first(where: { $0.id == id }) {
            model.interfaceMemory.remember(local, purpose:"Compare samples")
            let web = SideTask(kind:.web, title:"Archive", plan:.webpage)
            model.interfaceMemory.remember(web, purpose:"Inspect the source")
            do {
                _ = try await agent.execute("reuse_saved_ui", ["id":web.id.uuidString])
                failures.append("A web recipe accepted a missing page")
            } catch is CancellationError {
                checks.append("A saved web interface still checks its bound page")
            }
            agent.activeTaskID = UUID()
            defer { agent.activeTaskID = id }
            do {
                _ = try await agent.execute("reuse_saved_ui", ["id":id.uuidString, "state":["count":"31"], "complete":true])
                let copy = model.work.view(agent.activeTaskID).flatMap { model.work.artifact($0.selected) }
                check(copy?.values["count"] == "31" && !agent.preparedBrowser,
                      "Local reuse preserves fresh state without restoring an unrelated page")
            } catch { failures.append("Local reuse after page loss: " + error.localizedDescription) }
        }
        guard failures.isEmpty else { throw AppError.message(failures.joined(separator:" | ")) }
        return checks
    }

    #if DEBUG
    static func composition() async throws -> [String] {
        let trial = FreshExperiment()
        defer { trial.finish() }
        return try await composition(in:trial.model)
    }

    private static func creationBoundary() async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let form = TaskForm(inputs:[.init(key:"length",label:"Length",kind:"number")],
            outputs:[.init(key:"area",label:"Area")],buttons:[.init(action:"compute",label:"Compute")],
            compactSubject:"Tiles",compactKey:"area")
        var surface = TaskSurface(title:"Tiles",markup:try form.markup(),fields:["length"],
            actions:[.init(id:"compute",kind:.code,code:"return {state:{area:Number(input.length)**2}}")],
            state:["length":"5","area":"Pending"],
            checks:[.init(action:"compute",input:["length":"3"],expected:["area":"9"])],onCreate:"compute")
        surface.markup.interfaceLanguage = model.settings.preferredInterfaceLanguage
        let saved = FastCardReuseCheck.saved(surface)
        model.interfaceMemory.remember(saved,purpose:"Tiles")
        let agent = model.agent
        agent.nativeRequestActive = true
        agent.currentRequest = "Open a new tile project"
        let args:[String:Any] = ["id":saved.id.uuidString,"state":surface.state,"complete":true]
        _ = try await agent.execute("reuse_saved_ui",args)
        let id = agent.activeTaskID
        guard let key = model.work.view(id)?.selected, let item = model.work.artifact(key),
              item.values["area"] == "25", item.definition.onCreate == "compute" else {
            throw AppError.message("Declared initialization failed on creation")
        }
        let run = RequestRun(model:model,submission:GoalSubmission(request:"Reapply the design",history:[]))
        run.context = TaskRequestContext(input:"Reapply the design",receivedAt:.now,startPolicy:.interfaceFirst,
            submittedTaskID:id,owner:.workspace(id))
        try await RequestRun.$current.withValue(run) {
            let edit = run.agent
            edit.activeTaskID = id
            edit.currentRequest = "Reapply the design"
            edit.nativeRequestActive = true
            edit.interfaceTicket = model.beginTaskRevision(id,.interface)
            defer { if let ticket = edit.interfaceTicket { model.taskRevisions.finish(ticket) } }
            func present(_ name:String,_ draft:[String:Any]) async throws {
                _ = try await edit.executeWorkspaceTool(name,draft,revision:edit.steeringRevision)
            }
            try await present("present_ui",["title":"Tiles","patch":true,"state":["area":"Uncomputed"]])
            var revised = args
            revised["state"] = ["length":"5","area":"Uncomputed"]
            try await present("reuse_saved_ui",revised)
            let preserved = model.work.artifact(key)?.values["area"]
            try await present("present_ui",["title":"Latest tiles","patch":true])
            var invalid:[String:Any] = ["restorePrevious":true,"onCreate":"compute"]
            do {
                _ = try LocalCardPatch(&invalid,agent:edit)
                throw AppError.message("Restore accepted simultaneous edits")
            } catch is ToolArgumentError {}
            try await present("present_ui",["title":"Tiles","restorePrevious":true])
            guard preserved == "Uncomputed", model.work.artifact(key)?.values["area"] == preserved else {
                throw AppError.message("Edit unexpectedly ran initialization: " + (preserved ?? "missing"))
            }
        }
        model.closeLibraryCard(id)
        model.openLibraryCard(id,inCapsule:true)
        guard model.work.artifact(key)?.values["area"] == "Uncomputed" else { throw PipelineFailure.execution }
        await model.performWorkAction(viewID:id,action:"compute",fields:["length":"6"])?.value
        guard model.work.artifact(key)?.values["area"] == "36" else { throw PipelineFailure.execution }
    }

    private static func editControls(_ project:InstalledProject) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let copy = UUID()
        model.openLibraryCard(project.id,inCapsule:true)
        try model.commitTaskSurface(project.make(),id:copy,ticket:nil)
        for id in [project.id,copy] {
            guard let key = model.work.view(id)?.selected,
                  model.configureClock(id,fields:["clockZone0":"Asia/Tokyo"]),
                  let view = model.work.view(id) else { throw PipelineFailure.execution }
            let surface = try model.surfaceForView(view)
            guard let source = surface.runtime?.sources.first?.key,
                  let item = model.work.artifact(key), let bytes = model.preferences.data(forKey:"work.v1") else {
                throw PipelineFailure.execution
            }
            let version = ProjectEdit.version(id,in:model.work.snapshot)
            guard model.work.update(key,expecting:item.revision,persist:false,advanceRevision:false,{
                $0.values[source] = "New sample"
            }), ProjectEdit.version(id,in:model.work.snapshot) == version else { throw PipelineFailure.execution }
            try model.work.confirmDelivery(of:[view])
            let otherWriter = WorkRepository(defaults:model.preferences)
            guard otherWriter.update(key,expecting:item.revision,advanceRevision:false,{
                $0.values[source] = "Unrelated write"
            }) else { throw PipelineFailure.execution }
            do {
                try model.work.confirmDelivery(of:[view])
                throw AppError.message("A replaced persisted value passed delivery verification")
            } catch is EffectUnconfirmed {}
            model.preferences.set(bytes,forKey:"work.v1")
            var markup = surface.markup
            markup.html += "<label>Location note<input type='text' data-field='placeNote'></label>"
            let run = RequestRun(model:model,submission:GoalSubmission(request:"Add a location note",history:[]))
            run.context = TaskRequestContext(input:"Add a location note",receivedAt:.now,startPolicy:.interfaceFirst,
                submittedTaskID:id,owner:.workspace(id))
            try await RequestRun.$current.withValue(run) {
                let edit = run.agent
                edit.activeTaskID = id
                edit.currentRequest = "Add a location note"
                edit.nativeRequestActive = true
                edit.interfaceTicket = model.beginTaskRevision(id,.interface)
                defer { if let ticket = edit.interfaceTicket { model.taskRevisions.finish(ticket) } }
                let args:[String:Any] = ["title":surface.title,"patch":true,"fields":surface.fields + ["placeNote"],
                    "markup":try JSONSerialization.jsonObject(with:JSONEncoder().encode(markup)),
                    "state":["placeNote":"Studio"]]
                _ = try await edit.executeWorkspaceTool("present_ui",args,revision:edit.steeringRevision)
            }
            model.closeLibraryCard(id)
            model.openLibraryCard(id,inCapsule:true)
            let disk = WorkRepository(defaults:model.preferences)
            guard disk.view(id)?.selected == key, let saved = disk.artifact(key),
                  saved.definition.fields.contains("placeNote"), saved.values["placeNote"] == "Studio",
                  saved.values["clockZone0"] == "Asia/Tokyo",
                  disk.design(key)?.markup?.html.contains("placeNote") == true else {
                throw AppError.message("Control or previous setting missing on reopen")
            }
        }
    }

    private static func sharedBoundaries() async throws -> [String] {
        var failures = [String](), checks = [String]()
        func test(_ ok: Bool,_ label:String) {
            if ok { checks.append(label) } else { failures.append(label) }
        }
        let runtime = try TaskRuntimeSpec(sources:[TaskDataSource(key:"local",kind:.clock,format:.time),
            TaskDataSource(key:"office",kind:.clock,format:.time,timeZone:"Asia/Tokyo")]).validated(fields:[],at:.now)
        let decoded = try JSONDecoder().decode(TaskRuntimeSpec.self,from:JSONEncoder().encode(runtime))
        test(decoded.sources.map(\.timeZone) == [nil,"Asia/Tokyo"],"System zone stays dynamic and explicit zone stays fixed on reload")
        let moment = Date(timeIntervalSince1970:1234567890)
        let east = TimeZone(identifier:"Pacific/Auckland")!, west = TimeZone(identifier:"America/Toronto")!
        let readings = decoded.sources.map { $0.value(at:moment,systemZone:east) != $0.value(at:moment,systemZone:west) }
        test(readings == [true,false],"Only a system-bound clock changes after a simulated zone change")
        for project in InstalledProject.catalog {
            guard let keys = project.systemZoneKeys, !keys.isEmpty else { continue }
            let clocks = try project.make().runtime?.sources.filter { keys.contains($0.key) } ?? []
            test(clocks.count == keys.count && clocks.allSatisfy { $0.timeZone == nil },"Installed local clocks keep the system binding")
        }
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish(); AgentContinuityCheck.publicFixture = nil }
        let agent = model.agent
        agent.nativeRequestActive = true
        agent.currentRequest = "Prepare an unrelated record"
        var counts = [String:Int]()
        AgentContinuityCheck.publicFixture = { url in
            let name = url.lastPathComponent
            counts[name,default:0] += 1
            let response = HTTPURLResponse(url:url,statusCode:name == "denied" ? 403 : 200,httpVersion:nil,
                headerFields:["Content-Type":name == "markup" ? "text/html" : "text/plain"])!
            let text = name == "markup" ? "<html><body><script>const a=1</script></body></html>" : name == "empty" ? "" : "OK"
            return .init(data:Data(text.utf8),response:response,partial:false)
        }
        func read(_ name:String,raw:Bool = false) async throws -> Bool {
            let url = "https://archive.invalid/" + name
            let args:[String:Any] = ["urls":[url],"raw":raw]
            if agent.recovery.exhausted("read_public",args) { return false }
            do {
                let value = try await agent.execute("read_public",args)
                guard let row = (value["documents"] as? [[String:Any]])?.first else { return false }
                return raw ? row["sha256"] != nil : JSONText.encode(row).contains("OK")
            } catch let failure as SourceReadFailure {
                agent.recovery.sourceFailed(failure)
                return false
            }
        }
        test(try await read("short"),"Short plain text is readable")
        for name in ["markup","denied","empty"] {
            let first = try await read(name), repeated = try await read(name), raw = try await read(name,raw:true)
            test(!first && !repeated && raw == (name == "markup") && counts[name] == 1,"Reading scope and transport count for " + name)
        }
        let draft:[String:Any] = ["title":"Reading list","state":["value":"Unread"],
            "form":["outputs":[["key":"value","label":"Book"]],"compactKey":"value"] as [String:Any]]
        _ = try await agent.execute("run_code",["code":"return {state:{value:'different'}}"])
        _ = try await agent.execute("present_ui",draft)
        test(model.sideTasks.first(where:{$0.id == agent.activeTaskID})?.state["value"] == "Unread","Unrelated calculation cannot overwrite new project state")
        for explicit in [false,true] {
            let sourceTrial = FreshExperiment()
            defer { sourceTrial.finish() }
            let controller = sourceTrial.model.agent
            controller.nativeRequestActive = true
            controller.currentRequest = "Read the response and prepare a record"
            _ = try await controller.execute("read_public",["urls":["https://archive.invalid/short"]])
            let receipt = try await controller.execute("run_code",["bindings":[["name":"reading","observation":"https://archive.invalid/short","pointer":"/text"]],
                "code":"return {state:{value:input.reading}}"])
            guard let run = receipt["run_id"] as? String, controller.codeReceipt?.sourceValues != nil else { throw PipelineFailure.execution }
            _ = try await controller.execute("run_code", ["code":"return {state:{value:'unrelated'}}"])
            var proposal = draft
            if explicit { proposal["run_id"] = run }
            _ = try await controller.execute("present_ui",proposal)
            let value = sourceTrial.model.sideTasks.first(where:{$0.id == controller.activeTaskID})?.state["value"]
            test(value == (explicit ? "OK" : "Unread") && (controller.retainedSnapshot != nil) == explicit &&
                (controller.retainedReading != nil) == explicit,"Only an explicitly bound source supplies values and fallback evidence (bound=\(explicit))")
        }
        for explicit in [false,true] {
            let trial = FreshExperiment(), host = trial.model
            defer { trial.finish() }
            let agent = host.agent
            agent.currentRequest = "Make a cost calculator"
            agent.nativeRequestActive = true
            let inputs = ["amount":"120","people":"3"]
            let receipt = try await agent.execute("run_code",["code":TaskRuntimeCheck.splitCode,"input":inputs])
            guard let run = receipt["run_id"] as? String else { throw PipelineFailure.execution }
            var definition = TaskRuntimeCheck.surface()
            definition.state["share"] = "Not run"
            definition.checks = [.init(action:"calculate",input:["amount":"12","people":"2"],expected:["share":"6.00"])]
            if explicit { definition.runID = run }
            var args = try JSONSerialization.jsonObject(with:JSONEncoder().encode(definition)) as! [String:Any]
            args["complete"] = true
            _ = try await agent.execute("present_ui",args)
            let id = agent.activeTaskID
            func share() -> String? { host.sideTasks.first(where:{$0.id == id})?.state["share"] }
            test(share() == (explicit ? "40.00" : "Not run"),"Identical action and input use precomputed values only with an explicit receipt (bound=\(explicit))")
            let launcher = GoalProtocolCheck.launcher(host)
            defer { launcher.panel.orderOut(nil); launcher.commandPanel?.orderOut(nil); host.removePresentation(id) }
            guard host.selectTask(id,expanded:true) else { throw PipelineFailure.presentation }
            let page = try await GoalProtocolCheck.deliveredWeb(id,model:host,launcher:launcher,containing:["Calculate"])
            try await SimpleTaskPilot.click(page,action:"calculate",fields:["amount":"90","people":"2"])
            try await GoalProtocolCheck.waitFor { share() == "45.00" }
            test(share() == "45.00","User action calculates from the new input after delivery (bound=\(explicit))")
        }
        let decisions = FreshExperiment()
        defer { decisions.finish() }
        let host = decisions.model, question = "What is the sum?"
        let submission = GoalSubmission(request:question,history:[])
        for invalid in [#"{"action":"answer","message":"Draft","deliveries":[{"result":"A","evidence":"answer"}]}"#,
                        #"{"action":"unsupported"}"#] {
            var calls = 0
            host.commandUnderstandingCheck = { _ in
                calls += 1
                return calls == 1 ? invalid : #"{"action":"answer","message":"Corrected"}"#
            }
            let reply = try await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
                try await host.understandCommand(question,snapshot:CommandSnapshot(host,owner:nil,forced:false),submission:submission)
            }
            let payload = try StructuredResponse.arguments(reply.initialCall?.response ?? [:],named:"finish",allowJSON:false)
            let answer = try JSONSerialization.jsonObject(with:Data(payload.utf8)) as? [String:Any]
            test(calls == 2 && answer?["outcome"] as? String == "answer" && answer?["reply"] as? String == "Corrected",
                 "One model correction produces the corrected answer as the sole delivery")
        }
        let independent = FreshExperiment()
        defer { independent.finish() }
        let fresh = independent.model.agent
        fresh.nativeRequestActive = true
        fresh.currentRequest = "Prepare an independent project"
        var failed = false
        do { _ = try await fresh.execute("run_code",["code":"throw new Error('invalid trial')"]) } catch { failed = true }
        test(failed && fresh.codeReceipt == nil,"A failed calculation supplies no receipt")
        _ = try await fresh.execute("present_ui",draft)
        test(independent.model.sideTasks.first(where:{$0.id == fresh.activeTaskID})?.state["value"] == "Unread","A failed independent trial does not prevent delivery")
        let other = FreshExperiment()
        defer { other.finish() }
        let hidden = other.model
        _ = try hidden.startTimer(seconds:60,title:"Focus")
        hidden.beginAmbientRequest("Open Focus")
        hidden.agent.nativeRequestActive = true
        hidden.agent.currentRequest = "Open Focus"
        let catalog = try await hidden.agent.execute("card_library",["operation":"inspect","authorization":"requested"])
        guard let cards = catalog["cards"] as? [[String:Any]],let binding = cards.first(where:{$0["title"] as? String == "Focus"})?["binding"] as? String else { throw PipelineFailure.execution }
        let receipt = try await hidden.agent.execute("card_library",["operation":"open","bindings":[binding],"authorization":"requested"])
        test(receipt["verified"] as? Bool == false,"Already-open record with no mounted window cannot confirm presentation")
        guard failures.isEmpty else { throw AppError.message(failures.joined(separator:" | ")) }
        return checks
    }

    static func run() async throws -> [String] {
        var results = try await sharedBoundaries()
        let zone = TimeZone(identifier:"America/Los_Angeles")!
        let draft = CalendarDraft(title:"Lecture",start:"2026-12-08T09:00:00",end:"2026-12-08T10:00:00")
        let event = try CalendarService.prepare(draft,calendar:"Test",hostTimeZone:zone)
        results.append("Default zone " + event.sourceTimeZone + " local " + event.start)
        var overseas = draft
        overseas.timeZone = "Asia/Tokyo"
        let explicit = try CalendarService.prepare(overseas,calendar:"Test",hostTimeZone:zone)
        results.append("Explicit zone " + explicit.sourceTimeZone + " local " + explicit.start)
        func reuse(_ initialize:String?) async throws -> String {
            let trial = FreshExperiment(), model = trial.model
            defer { trial.finish() }
            var surface = try EverydayCard.percent.surface(title:"Arithmetic",chinese:false)
            surface.checks = [.init(action:"calculate",input:["base":"54","value":"50","mode":"off"],expected:["answer":"27"])]
            surface.markup.interfaceLanguage = model.settings.preferredInterfaceLanguage
            let task = FastCardReuseCheck.saved(surface)
            model.interfaceMemory.remember(task,purpose:"Arithmetic")
            let agent = model.agent
            agent.nativeRequestActive = true
            agent.currentRequest = "Open the form"
            var input:[String:Any] = ["id":task.id.uuidString,"state":["base":"84","value":"50","mode":"off","answer":"Pending","context":""],"complete":true]
            input["initialize"] = initialize
            _ = try await agent.execute("run_code",["code":"return {state:{answer:'Unrelated'}}"])
            let receipt = try await agent.execute("reuse_saved_ui",input)
            return model.work.view(agent.activeTaskID).flatMap { model.work.artifact($0.selected)?.values["answer"] } ?? String(JSONText.encode(receipt).prefix(100))
        }
        for selection in [nil,"calculate"] as [String?] {
            do { results.append((selection ?? "None")+" → "+(try await reuse(selection))) }
            catch { results.append(error.localizedDescription) }
        }
        guard event.start == draft.start, event.sourceTimeZone == zone.identifier,
              explicit.start == "2026-12-07T16:00:00", results.suffix(2) == ["None → Pending","calculate → 42"] else {
            throw AppError.message(results.joined(separator:" | "))
        }
        try await creationBoundary()
        results.append("Declared initializer runs on creation, skips reuse on an existing object, edit, restore and reopen, and remains directly runnable")
        let entries = try InstalledProject.load()
        let verification = FreshExperiment()
        defer { verification.finish() }
        let included = Set(entries.map(\.key))
        guard included.isSuperset(of: EverydayCard.allCases.map(\.rawValue) + ["countdown", "currency", "weather"]),
              !included.contains("calculator"), let clock = entries.first(where: { $0.key == "clock" }),
              LaunchableApp.installed().contains(where: { $0.bundleID == "com.apple.calculator" })
        else { throw AppError.message("Missing installed card or system Calculator") }
        results.append("The built-in library leaves Calculator to the macOS application catalog")
        try await editControls(clock)
        results.append("A built-in and its independent copy retain the same custom input and prior time zone across reopen")
        for entry in entries {
            do {
                let surface = try entry.make()
                try await TaskVerification.validateActions(surface,runtime:verification.model.taskCode,required:true,origin:.saved)
                if surface.markup.program != nil { try await CardAppProbe.verify(surface) }
            }
            catch { throw AppError.message(entry.key + " · " + String(describing:error)) }
        }
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        guard let item = entries.first(where: { $0.key == "counter" }),
              model.work.view(item.id) == nil, model.libraryQuickTask(item.id) == nil else { throw PipelineFailure.execution }
        model.openLibraryCard(item.id, inCapsule:true)
        guard let key = model.work.view(item.id)?.selected else { throw AppError.message(model.lastActionError ?? "No installed instance") }
        await model.performWorkAction(viewID:item.id, action:"add", fields:[:])?.value
        model.renameLibraryCard(item.id, to:"Specimens")
        model.closeLibraryCard(item.id)
        model.openLibraryCard(item.id, inCapsule:true)
        let copy = UUID()
        try model.commitTaskSurface(item.make(), id:copy, ticket:nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let export = AgentMemoryReset(root:root,defaults:model.preferences,domain:trial.suite)
        let other = UUID()
        try model.commitTaskSurface(item.make(), id:other, ticket:nil)
        let folder = try await export.userContent(model)
        let cards = folder.appendingPathComponent("Cards")
        func filenames() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath:cards.path) }
        guard try filenames().count == 2 else { throw AppError.message("User export must separate two identical cards and omit installed originals") }
        model.renameLibraryCard(copy,to:"Fabric lots")
        _ = try await export.userContent(model)
        let handEdited = cards.appendingPathComponent("Fabric lots.json")
        let marker = Data("Manual document".utf8)
        try marker.write(to:handEdited)
        model.renameLibraryCard(copy,to:"Finished lots")
        _ = try await export.userContent(model)
        guard try Data(contentsOf:handEdited) == marker, try filenames().count == 3 else { throw AppError.message("Manual files were overwritten") }
        let long = Data(String(repeating:"long content",count:2000).utf8)
        let file = try model.publishWorkFile(name:"Record.txt",content:String(decoding:long,as:UTF8.self),id:UUID(),ticket:nil)
        defer { file.discardUnpublished() }
        _ = try await export.userContent(model)
        guard try Data(contentsOf:folder.appendingPathComponent("Documents/Record.txt")) == long else { throw AppError.message("Missing document body") }
        results.append("Finder separates same-name cards, preserves manual edits, excludes built-ins and copies complete documents")
        model.work.removeView(item.id)
        let store = WorkRepository(defaults:model.preferences)
        guard store.view(item.id)?.selected == key, store.artifact(key)?.values["total"] == "1",
              model.libraryQuickTask(item.id)?.title == "Specimens" else { throw PipelineFailure.execution }
        results.append("Closing and reopening a built-in preserves the original identity and stored values")
        let clean = verification.model.interfaceMemory
        let offered = Set(clean.catalogue.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) })
        guard offered == InstalledProject.ids, try offered.allSatisfy({ try clean.recipe($0.uuidString).id == $0 }),
              let unopened = entries.first(where: { $0.source != nil }) else {
            throw AppError.message("Clean discovery and reusable identities differ: "+String(offered.count))
        }
        for entry in entries where entry.initialInputs != nil {
            let app = verification.model
            let id = UUID(), list = entry.initialInputs?.contains("items") == true
            try await app.openInstalledCopy(entry,request:"Create",id:id,content:list ? nil : "Blue",items:list ? ["Ink","Paper"] : nil)
            guard let view = app.work.view(id), let item = app.work.artifact(view.selected),
                  item.values["summary"] == (list ? "0 / 2" : "Blue") else { throw PipelineFailure.execution }
            let surface = try app.surfaceForView(view)
            let steps: [CardProgram.Check] = list ? [.init(selector:"li input[type=checkbox]",expect:["summary":"1 / 2"])] :
                [.init(selector:"textarea",value:"Violet",expect:["body":"Violet"])]
            let action = try await CardAppProbe.operate(surface,steps:steps,preview:false)
            try app.work.saveAppChanges(action.patch,surface:surface,view:view,item:item)
            app.closeLibraryCard(id)
            app.openLibraryCard(id,inCapsule:true)
            guard WorkRepository(defaults:app.preferences).artifact(view.selected)?.values["summary"] == (list ? "1 / 2" : "Violet")
            else { throw AppError.message("The seeded project lost its WebKit edits") }
        }
        results.append("Text and item inputs use ordinary project storage, accept real edits and retain them after reopening")
        model.renameLibraryCard(other,to:"Specimens")
        let removed = await model.trashLibraryCards([copy,item.id,unopened.id])
        let defaults = UserDefaults(suiteName:trial.suite)!
        let reopened = AppModel(defaults:defaults)
        reopened.isLiveTest = true
        reopened.loadSideTasks()
        reopened.openLibraryCard(item.id,inCapsule:true)
        guard removed == [copy,item.id,unopened.id], reopened.work.view(item.id) == nil,
              reopened.libraryItems.contains(where: { $0.id == other && $0.title == "Specimens" }),
              reopened.libraryItems.contains(where: { $0.id == copy && $0.trashed }),
              [item,unopened].allSatisfy({ entry in
                !reopened.libraryItems.contains(where: { $0.id == entry.id }) &&
                (try? reopened.interfaceMemory.recipe(entry.id.uuidString)) == nil &&
                InstalledProject.local(entry.key,in:defaults) == nil
              }) else { throw AppError.message("A removed project resurfaced or affected its independent copy") }
        try export.request()
        try export.finish()
        guard InstalledProject.removed(in:defaults) == [item.id,unopened.id] else { throw PipelineFailure.execution }
        try export.request(resetApp:true)
        try export.finish()
        guard InstalledProject.available(in:defaults).count == entries.count, InstalledProject.removed(in:defaults).isEmpty,
              WorkRepository(defaults:defaults).view(item.id) == nil else { throw PipelineFailure.execution }
        results.append("Catalog IDs resolve in a clean library. Removing an opened and unopened built-in survives reload and memory clear. Reset App restores defaults")
        return results
    }
    #endif
}
