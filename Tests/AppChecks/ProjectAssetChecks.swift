#if DEBUG
import AppKit
import CryptoKit
import WebKit

@MainActor
enum ProjectAssetChecks {
    static func sampleChart(verify:(Bool,String)throws->Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".csv")
        defer {
            try? FileManager.default.removeItem(at:file)
            for id in model.detachedIDs { model.removePresentation(id) }
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        try Data("3,8,4,1".utf8).write(to:file)
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","location":"window","deliveries":[{"result":"Rainfall summary","target":"new","evidence":"project","clipboard":"image/png"}]}"#
        }
        let program:[String:Any] = [
            "html":"""
            <input type="file" hidden><button id="pick">Import</button><button id="scale">Double</button>
            <output></output><img alt="Rainfall" id="chart">
            <button id="words" data-copy="">Copy sum</button><button id="picture" data-copy="" data-copy-type="image/png">Copy chart</button>
            """,
            "css":"img,output{display:block;margin:8px 0}",
            "valueKey":"total",
            "script":"""
            const find=s=>document.querySelector(s), file=find('input');
            let values=state.samples.split(',').map(Number);
            function draw(){
              const total=String(values.reduce((a,b)=>a+b,0));
              const c=document.createElement('canvas'); c.width=120;c.height=32;
              const ctx=c.getContext('2d');ctx.fillStyle='#3556af';
              values.forEach((v,i)=>ctx.fillRect(i*30,32-v,20,v));
              find('#picture').dataset.copy=find('img').src=c.toDataURL();
              find('#words').dataset.copy=find('output').textContent=total;
              return total;
            }
            function change(a){ values=a; save({samples:a.join(','),total:draw()}) }
            find('#scale').onclick=()=>change(values.map(x=>x*2));
            find('#pick').onclick=()=>file.click();
            file.onchange=async()=>change((await file.files[0].text()).split(',').map(Number));
            draw()
            """,
            "checks":[["selector":"#scale","expect":["total":"6"]] as [String:Any],
                      ["selector":"#words","copiedFrom":"output"],
                      ["selector":"#picture","copiedFrom":"#chart","copiedAs":"source","copiedType":"image/png"]]]
        let proposal:[String:Any] = ["title":"Rainfall","state":["samples":"1,2","total":"3"],"app":program,"goal":0,"complete":true]
        model.agent.completionOverride = { _ in
            ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(proposal)).call]]
        }
        model.selectChat(true,restoreFocus:false)
        try await GoalProtocolCheck.enter("Read rainfall from a local CSV. Let me copy a chart as an image and the total as text.",model:model,launcher:launcher)
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty }
        guard let task = model.sideTasks.first(where:{ $0.taskSurface?.markup.program != nil }), let surface = task.taskSurface else {
            throw AppError.message("Rainfall project missing. " + (model.messages.last?.text ?? ""))
        }
        for fault in 0...2 {
            var bad = surface
            switch fault {
            case 0: bad.markup.program?.checks.removeLast()
            case 1: bad.markup.program?.script += ";document.querySelector('#picture').dataset.copyType='text/plain'"
            default: bad.markup.program?.script += ";document.querySelector('#scale').addEventListener('click',()=>document.querySelector('#picture').dataset.copy='data:image/png;base64,SGVsbG8=')"
            }
            do { try await CardAppProbe.verify(bad); throw AppError.message("Invalid image control passed \(fault)") }
            catch let error as ToolArgumentError where error.checkFailure == .clipboard {
                try verify(true,["A verified text button cannot cover an untested picture button","Reject a data URL copied as text","Reject mislabeled image bytes"][fault])
            }
        }
        let web = try await GoalProtocolCheck.deliveredWeb(task.id,model:model,launcher:launcher,containing:["Copy chart"])
        guard let session = web.uiDelegate as? CardAppSession, session.privateClipboard else { throw PipelineFailure.execution }
        let unsolicited = try await web.callAsyncJavaScript("""
            try { await navigator.clipboard.writeText('unsolicited');return true } catch { return false }
            """, arguments:[:],in:nil,contentWorld:.page) as? Bool
        try verify(unsolicited == false && session.clipboardReceipt == nil,"A card cannot write without a live gesture")
        var selections = 0
        session.chooseTestFiles = { selections += 1; return [file] }
        defer { session.chooseTestFiles = nil }
        try await CardAppProbe.click(web,"#pick")
        try await GoalProtocolCheck.waitFor { (model.work.view(task.id)?.selected).flatMap { model.work.artifact($0)?.values["total"] } == "16" }
        try verify(selections == 1,"The delivered project reads the chosen file exactly once")
        try await CardAppProbe.click(web,"#words")
        try await GoalProtocolCheck.waitFor { session.copied == "16" }
        try await CardAppProbe.click(web,"#picture")
        try await GoalProtocolCheck.waitFor { session.clipboardReceipt?.format == .png }
        guard let image = session.clipboardReceipt?.bytes, let bitmap = NSBitmapImageRep(data:image) else { throw PipelineFailure.execution }
        func height(_ bitmap:NSBitmapImageRep, _ x:Int) -> Int {
            (0..<bitmap.pixelsHigh).filter { (bitmap.colorAt(x:x,y:$0)?.alphaComponent ?? 0) > 0 }.count
        }
        try verify(bitmap.pixelsWide == 120 && [5,35,65,95].map { height(bitmap,$0) } == [3,8,4,1],
            "Selected CSV produces a verified text total and independently decoded chart pixels")
        _ = try await web.evaluateJavaScript("""
            (()=>{const b=document.createElement('button');b.id='multiple';b.innerText='Bundle';
            b.onclick=async()=>{try{
              await navigator.clipboard.write([new ClipboardItem({'text/plain':'Total','image/png':new Blob(['bad'])})]);
              b.dataset.result='truncated';
            }catch(e){b.dataset.result=e.name}};
            document.body.append(b)})()
            """)
        try await CardAppProbe.click(web,"#multiple")
        try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("!!document.querySelector('#multiple').dataset.result") as? Bool == true }
        let response = try await web.evaluateJavaScript("document.querySelector('#multiple').dataset.result") as? String
        try verify(response == "NotSupportedError" && session.clipboardReceipt?.bytes == image,
                   "Reject multiple representations explicitly without truncating to the first")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try WorkflowOutput(filename:"rain.png",data:image).copy(to:board)
        let revision = board.changeCount
        for invalid in [ClipboardFormat.jpeg,.svg] {
            do { _ = try ClipboardReceipt.write(image,as:invalid,to:board); throw PipelineFailure.execution }
            catch is CocoaError {}
        }
        try verify(board.changeCount == revision && board.data(forType:.png) == image && NSImage(pasteboard:board)?.isValid == true,
                   "Wrong image format preserves the previous pasteable file")
        model.closeTask(task.id)
        guard let location = model.openLibraryCard(task.id),
              try await model.waitForProject(task.id,version:model.work.view(task.id)?.selected,at:location,until:.now + .seconds(4)),
              let content = model.displayedProject(task.id)?.contentView, let restored = GoalProtocolCheck.web(content),
              let fresh = restored.uiDelegate as? CardAppSession, fresh.privateClipboard else { throw PipelineFailure.execution }
        try await CardAppProbe.click(restored,"#scale")
        try await CardAppProbe.click(restored,"#picture")
        try await GoalProtocolCheck.waitFor { fresh.clipboardReceipt?.format == .png }
        guard let revised = fresh.clipboardReceipt?.bytes, let pixels = NSBitmapImageRep(data:revised) else { throw PipelineFailure.execution }
        try verify(restored !== web && [5,35,65,95].map { height(pixels,$0) } == [6,16,8,2],
                   "Reopen imported values, recompute, copy and check changed pixels")
    }

    static func copyRoundTrip(verify:(Bool,String)throws->Void) async throws {
        try await sampleChart(verify:verify)
        let distribution = URL(fileURLWithPath:".local/runtime-cache/tex-svg-full-3.2.2.js")
        enum Scenario { case renderer, manifest, correction, distribution }
        var scenarios:[Scenario] = [.renderer,.manifest,.correction]
        if FileManager.default.fileExists(atPath:distribution.path) { scenarios.append(.distribution) }
        for kind in scenarios {
            let external = kind == .distribution, formula = kind == .renderer || external
            let trial = FreshExperiment(), model = trial.model
            let launcher = GoalProtocolCheck.launcher(model)
            defer {
                for id in model.detachedIDs { model.removePresentation(id) }
                launcher.commandPanel?.orderOut(nil)
                launcher.panel.orderOut(nil)
                trial.finish()
            }
            model.settings.main = Endpoint(baseURL:"https://example.invalid/v1", model:"fixture")
            model.settings.useFast = false
            let title = formula ? "Typesetter" : "Manifest"
            let request = external ? "把输入的数学公式画成矢量图，让我一键复制 SVG 源码" : formula ? "做一个 tex 公式转 svg，支持复制的工具" : "Turn a list of books into JSON and let me copy the result"
            let sample = formula ? "x^2" : "Ink,Paper"
            let convert = external ? "new XMLSerializer().serializeToString(MathJax.tex2svg(value).querySelector('svg'))" : formula ? "orvletTypeset(value)" : "JSON.stringify(value.split(','))"
            let script = """
            \(external ? "await MathJax.startup.promise;" : "")
            const field=document.querySelector('#entryText'), out=document.querySelector('#result'), button=document.querySelector('#copy');
            function render(value) {
              const text=\(convert);
              out.value=text;button.dataset.copy=text;
              if(text.startsWith('<svg'))document.querySelector('#preview').innerHTML=text;
            }
            field.value=state.entryText;
            field.oninput=()=>{render(field.value);save({entryText:field.value})};
            render(field.value)
            """
            var app:[String:Any] = [
                "html":"<input id='entryText' aria-label='Source'><div id='preview'></div><textarea id='result' readonly aria-label='Result'></textarea><button id='copy' data-copy=''>Copy</button>",
                "css":"input,textarea{width:100%;display:block;margin-bottom:8px}#preview{min-height:40px}",
                "valueKey":"entryText","script":script,
                "checks":[["selector":"#entryText","value":sample,"expect":["entryText":sample]] as [String:Any],
                          ["selector":"#copy","copiedFrom":"#result"]]]
            let remote = external ? "https://cdn.jsdelivr.net/npm/mathjax@3.2.2/es5/tex-svg-full.js" : "https://fixture.invalid/renderer-3.2.2.js"
            let oldFixture = AgentContinuityCheck.publicFixture
            defer { AgentContinuityCheck.publicFixture = oldFixture }
            var reads = 0
            if formula {
                let bytes = try Data(contentsOf:external ? distribution : URL(fileURLWithPath:"Tests/Fixtures/formula-renderer.js"))
                let digest = try BoundResource(data:bytes,mime:nil).digest
                if external { try verify(digest == "a4354ff94fd868aea0cc6eaaa79a57fda0588646fc46ee3700a349ee0a11cbe6","Verify public distribution bytes") }
                AgentContinuityCheck.publicFixture = { url in
                    guard url.absoluteString == remote else { throw URLError(.badURL) }
                    reads += 1
                    return .init(data:bytes,response:HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/javascript"])!,partial:false)
                }
                app["dependencies"] = [["url":remote,"sha256":digest]]
            }
            let proposal:[String:Any] = ["title":title,"state":["entryText":"A"],"app":app,"goal":0,"complete":true]
            let resolution = JSONText.encode(["action":"task","location":"window","deliveries":[["result":title,"evidence":"project","target":"new"]]] as [String:Any])
            model.commandUnderstandingCheck = { _ in resolution }
            var attempts = 0
            model.agent.completionOverride = { _ in
                attempts += 1
                if formula && attempts == 1 {
                    return ["tool_calls":[RequestStep(tool:"read_public",arguments:JSONText.encode(["urls":[remote],"raw":true] as [String:Any])).call]]
                }
                if kind == .correction && attempts == 1 {
                    var invalid = proposal, draft = app
                    draft["script"] = script.replacingOccurrences(of:"button.dataset.copy=text",with:"button.dataset.copy='wrong'")
                    invalid["app"] = draft
                    return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(invalid)).call]]
                }
                return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(proposal)).call]]
            }
            model.selectChat(true,restoreFocus:false)
            try await GoalProtocolCheck.enter(request,model:model,launcher:launcher)
            try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty }
            guard let task = model.sideTasks.first(where: { $0.taskSurface?.markup.program != nil }) else {
                let paths = (model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []).compactMap { ($0["fieldPath"] as? String) ?? ($0["reasonCode"] as? String) }
                throw AppError.message("Composer \(title), \(attempts) decisions: \(paths) " + String((model.messages.last?.text ?? "no response").prefix(210)))
            }
            if kind == .correction {
                let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
                let failed = events.filter { $0["event"] as? String == "card_check_failed" }
                try verify(attempts == 2 && failed.count == 1 && failed.first?["reasonCode"] as? String == "clipboard" &&
                    failed.first?["stage"] as? String == "step_2" && !JSONText.encode(failed).contains("wrong"),
                    "Reject stale copied bytes, report only the failed step and accept a corrected candidate on one repair")
            } else {
                try verify(reads == (formula ? 1 : 0) && attempts == (formula ? 2 : 1),"Read dependency once and present without repair")
            }
            let web = try await GoalProtocolCheck.deliveredWeb(task.id,model:model,launcher:launcher,containing:["Copy"])
            guard let session = web.uiDelegate as? CardAppSession, session.privateClipboard else { throw PipelineFailure.execution }
            _ = try await web.callAsyncJavaScript("const el=document.querySelector('#entryText');el.value=sample;el.dispatchEvent(new Event('input'))",arguments:["sample":sample],in:nil,contentWorld:.page)
            try await CardAppProbe.click(web,"#copy")
            try await GoalProtocolCheck.waitFor { session.copied != nil }
            guard let copied = session.copied, let output = try await web.evaluateJavaScript("document.querySelector('#result').value") as? String,
                  copied == output, !output.isEmpty else { throw PipelineFailure.execution }
            if formula {
                let doc = try XMLDocument(xmlString:copied)
                let drawn = try await web.evaluateJavaScript("document.querySelector('#preview svg')?.getBoundingClientRect().width>0") as? Bool
                try verify(drawn == true && doc.rootElement()?.name == "svg" && !(try doc.nodes(forXPath:"//*[local-name()='path']")).isEmpty,
                           external ? "Public MathJax distribution renders SVG and copies exact XML" : "Composer to rendered formula and private clipboard with SVG paths")
            } else {
                try verify(try JSONDecoder().decode([String].self,from:Data(copied.utf8)) == ["Ink","Paper"],"Unrelated generated JSON matches copied bytes")
            }
            if kind == .manifest, let surface = task.taskSurface {
                let visibility = try await web.callAsyncJavaScript("""
                    const parent=document.createElement('div'),child=document.createElement('span');
                    child.textContent='sample';parent.append(child);document.body.append(parent);
                    const measure=()=>['','opacity:0','display:none','visibility:hidden'].map(style=>{
                      parent.style.cssText=style; return cardVisible(child)
                    })
                    const normal=measure();
                    Object.defineProperty(child,'checkVisibility',{value:undefined});
                    const fallback=measure();parent.remove();
                    return [normal,fallback];
                    """,arguments:[:],in:nil,contentWorld:.world(name:"orvlet.observer")) as? [[Bool]]
                try verify(visibility == Array(repeating:[true,false,false,false],count:2),"Visibility evidence rejects hidden ancestors even without checkVisibility")
                var snippet = surface
                snippet.markup.program?.html += "<strong id='snippet'>Excerpt</strong>"
                snippet.markup.program?.checks[1].copiedFrom = "#snippet"
                snippet.markup.program?.checks[1].copiedAs = .markup
                snippet.markup.program?.script += ";field.addEventListener('input',()=>button.dataset.copy=document.querySelector('#snippet').outerHTML)"
                try await CardAppProbe.verify(snippet)
                snippet.markup.program?.checks[1].copiedAs = .text
                do { try await CardAppProbe.verify(snippet); throw PipelineFailure.execution }
                catch let error as ToolArgumentError where error.checkFailure == .clipboard {
                    try verify(true,"HTML markup and visible text require distinct clipboard bytes")
                }
                for selector in ["#copy","#result"] {
                    var invalid = surface
                    invalid.markup.program?.checks[1].copiedFrom = selector
                    invalid.markup.program?.script += ";button.dataset.copy='stale';field.addEventListener('input',()=>button.dataset.copy='stale')"
                    do { try await CardAppProbe.verify(invalid); throw PipelineFailure.execution }
                    catch let error as ToolArgumentError where error.checkFailure == .clipboard {
                        try verify(true,"Reject a circular or stale clipboard comparison for \(selector)")
                    }
                }
            }
            try await GoalProtocolCheck.waitFor { model.sideTasks.first(where:{$0.id == task.id})?.taskSurface?.state["entryText"] == sample }
            if external {
                let original = model.work.view(task.id)?.selected
                model.openTaskConversation(task.id)
                model.commandUnderstandingCheck = { _ in
                    #"{"action":"task","target":"t0","deliveries":[{"result":"Copy the image","evidence":"project","clipboard":"image/svg+xml","target":"t0"}]}"#
                }
                let imageScript = script.replacingOccurrences(of:"button.dataset.copy=text;",with:"") + """
                ;button.onclick=async()=>{
                  try {
                    const blob=new Blob([out.value],{type:'image/svg+xml'});
                    await navigator.clipboard.write([new ClipboardItem({[blob.type]:blob})]);
                    button.dataset.outcome='copied';
                  } catch {button.dataset.outcome='unsupported'}
                }
                """
                let change:[String:Any] = [
                    "html":(app["html"] as! String).replacingOccurrences(of:"data-copy=''>Copy<",with:">Copy SVG<"),
                    "script":imageScript,
                    "checks":[["selector":"#entryText","value":sample,"expect":["entryText":sample]] as [String:Any]]]
                var attempts = 0
                model.agent.completionOverride = { _ in
                    attempts += 1
                    var proposal = change
                    if attempts > 1 {
                        proposal["checks"] = (change["checks"] as! [[String:Any]]) + [
                            ["selector":"#copy","copiedFrom":"#result","copiedType":"image/svg+xml"]]
                    }
                    let edit:[String:Any] = ["title":title,"complete":true,"appEdit":proposal]
                    return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(edit)).call]]
                }
                try await GoalProtocolCheck.enter("我希望直接复制 svg 图片。",model:model,launcher:launcher)
                try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty }
                try verify(attempts == 2,"Require image evidence before accepting a clipboard edit, then allow correction")
                guard let key = original else { throw PipelineFailure.execution }
                let saved = WorkRepository(defaults:model.preferences)
                try verify(saved.view(task.id)?.selected == key && saved.artifact(key)?.values["entryText"] == sample &&
                    saved.design(key)?.markup?.program?.html.contains("Copy SVG") == true && reads == 1,
                    "Composer edit preserves project identity, input and locked library without re-fetching")
            }
            model.closeTask(task.id)
            let version = model.work.view(task.id)?.selected
            guard let location = model.openLibraryCard(task.id),
                  try await model.waitForProject(task.id,version:version,at:location,until:.now + .seconds(4)),
                  let window = model.displayedProject(task.id), let content = window.contentView,
                  let reopened = GoalProtocolCheck.web(content), !reopened.isHiddenOrHasHiddenAncestor, !reopened.visibleRect.isEmpty else {
                throw AppError.message("The restored project did not render in its window")
            }
            if external {
                try verify(location == .window && model.commandPanelVisible && launcher.commandPanel?.isVisible == true,
                    "The edited project reopens independently while its conversation stays visible")
            }
            try await GoalProtocolCheck.waitFor { try await reopened.evaluateJavaScript("document.querySelector('#entryText').value") as? String == sample }
            try verify(reopened !== web,"Reopened project renders the saved input in a fresh view")
            if external {
                guard let restored = reopened.uiDelegate as? CardAppSession, restored.privateClipboard else { throw PipelineFailure.execution }
                if let png = try await reopened.takeSnapshot(configuration:nil).tiffRepresentation.flatMap({ NSBitmapImageRep(data:$0) })?.representation(using:.png,properties:[:]) {
                    try png.write(to:URL(fileURLWithPath:"/tmp/orvlet-project-reopened.png"),options:.atomic)
                }
                let label = try await reopened.evaluateJavaScript("document.querySelector('#copy').textContent") as? String
                try await CardAppProbe.click(reopened,"#copy")
                try await GoalProtocolCheck.waitFor { try await reopened.evaluateJavaScript("!!document.querySelector('#copy').dataset.outcome") as? Bool == true }
                let outcome = try await reopened.evaluateJavaScript("document.querySelector('#copy').dataset.outcome") as? String
                try verify(outcome == "copied","Composer accepted the edit, but the actual Copy SVG click reported " + (outcome ?? "no outcome"))
                let actual = try await reopened.evaluateJavaScript("document.querySelector('#result').value") as? String
                guard let fallback = restored.clipboardReceipt?.png, let bitmap = NSBitmapImageRep(data:fallback) else {
                    throw AppError.message("Missing pasteable raster fallback")
                }
                try fallback.write(to:URL(fileURLWithPath:"/tmp/orvlet-clipboard-actual.png"),options:.atomic)
                let hasInk = (0..<bitmap.pixelsHigh).contains { y in
                    (0..<bitmap.pixelsWide).contains { x in (bitmap.colorAt(x:x,y:y)?.alphaComponent ?? 0) > 0 }
                }
                try verify(hasInk, "The image fallback contains visible pixels")
                try verify(label == "Copy SVG" && restored.clipboardReceipt?.format == .svg && restored.clipboardReceipt?.bytes == actual.map({ Data($0.utf8) }) && restored.clipboardReceipt?.png.flatMap({ NSImage(data:$0) })?.isValid == true && actual?.contains("<path") == true && reads == 1,
                    "Reopen and use the modified control with saved data and the same dependency")
            }
        }
    }

    static func roundTrip(verify:(Bool,String)throws->Void) async throws {
        let test = FreshExperiment(), model = test.model
        let launcher = GoalProtocolCheck.launcher(model)
        let id = UUID()
        defer {
            model.removePresentation(id)
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            test.finish()
        }
        let first = ProjectProgram.Step(op:.python,code:"open('counts.txt','w').write(str(sum(map(int,inputs['text'].split()))))",filename:"counts.txt",
            setup:"",checks:[["requirement":"Matches source quantities","expression":"int(files['counts.txt'])==sum(map(int,inputs['text'].split()))"]])
        let plan = ProjectProgram(source:.field,steps:[first,.init(op:.transform,code:"return {state:{text:String(Number(input.text)*2)}}"),
            .init(op:.python,code:"open('inventory.csv','w').write('total'+chr(10)+inputs['text'])",filename:"inventory.csv",setup:"",
                  checks:[["requirement":"CSV total matches processed value","expression":"files['inventory.csv'].decode().splitlines()==['total',inputs['text']]"]])],
            button:"Count",label:"Units",sample:"1 2")
        let app = CardProgram(html:"<input data-field='input'><button data-action='process'>Count</button><output></output>",
            script:"""
            async function render(){
              const a=await artifact.read();
              document.querySelector('output').textContent=a.status==='available'?'Units × '+atob(a.url.split(',')[1]).split(String.fromCharCode(10))[1]:'Ready';
            }
            onUpdate(e=>{if(e.phase==='completed')render()});await render();
            """,valueKey:"result",checks:[.init(selector:"button")],live:true)
        var surface = TaskSurface(title:"Inventory",markup:try app.markup(),fields:["input"],
            actions:[TaskSurfaceAction(workflow:plan,id:"process",kind:.workflow)],state:["input":"4 7","result":"Ready"])
        let scope = ToolExecutionContext()
        try await ToolExecutionScope.$current.withValue(scope) {
            scope.requiredClipboard = [.text]
            var missing = surface
            missing.markup.program?.html += "<button id='extra'>Transfer</button><button id='adjust'>Adjust</button>"
            missing.markup.program?.script += ";document.querySelector('#extra').onclick=()=>navigator.clipboard.writeText('stale');document.querySelector('#adjust').onclick=()=>document.querySelector('output').textContent='Adjusted'"
            missing.markup.program?.checks.append(.init(selector:"#adjust",text:"Adjusted"))
            do {
                try await model.agent.checkSurface(missing,retainedWorkflow:plan)
                throw AppError.message("A native output impersonated a missing in-app copy check")
            } catch let error as ToolArgumentError where error.checkFailure == .clipboard {
                try verify(true,"An existing native file copy cannot verify an unrelated in-app button")
            }
            scope.requiredClipboard = []
            scope.requiredOutputClipboard = [.text]
            try await model.agent.checkSurface(surface,retainedWorkflow:plan)
            try verify(true,"Explicit native file copy is verified through the process output")
        }
        try model.commitTaskSurface(try surface.validated(),id:id,ticket:nil)
        guard let identity = model.work.view(id)?.selected, model.selectTask(id,expanded:true) else { throw PipelineFailure.presentation }
        func page() async throws -> WKWebView {
            try await GoalProtocolCheck.waitFor { model.projectMounts.allObjects.contains { $0.id == id && $0.ready() } }
            guard let web = model.projectMounts.allObjects.first(where:{ $0.id == id && $0.ready() })?.view as? WKWebView else { throw PipelineFailure.presentation }
            return web
        }
        let web = try await page()
        try await CardAppProbe.click(web,"button")
        try await GoalProtocolCheck.waitFor {
            try await web.evaluateJavaScript("document.querySelector('output').textContent") as? String == "Units × 22"
        }
        guard let output = model.workflowOutput(for:id) else { throw PipelineFailure.execution }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at:file) }
        try output.writeVerified(to:file)
        try verify(try Data(contentsOf:file) == Data("total\n22".utf8),"Real project click → verified bytes → JS → Python → custom preview and export")
        var changed = plan
        changed.steps[1].code = "return {state:{text:String(Number(input.text)*3)}}"
        _ = try await changed.probe(model:model)
        surface.actions[0].workflow = changed
        try model.commitTaskSurface(try surface.validated(),id:id,ticket:nil)
        try verify(model.work.view(id)?.selected == identity && model.workflowOutput(for:id) == output,"Editing keeps the existing verified file and identity")
        await model.performWorkAction(viewID:id,action:"process",fields:["input":"bad"])?.value
        try verify(model.workflowIssue(for:id) != nil && model.workflowOutput(for:id) == output,"Invalid data preserves the last file")
        await model.performWorkAction(viewID:id,action:"process",fields:["input":"5 8"])?.value
        model.closeTask(id)
        guard model.restoreHistoryTask(id) else { throw AppError.message("Could not reopen the project") }
        let restored = WorkRepository(defaults:model.preferences)
        try verify(restored.view(id)?.selected == identity && restored.artifact(identity)?.definition.actions.first?.workflow == changed &&
                   model.workflowOutput(for:id)?.data == Data("total\n39".utf8),"Reload original identity, modified implementation and recovered output")
        let reopened = try await page()
        try await GoalProtocolCheck.waitFor { try await reopened.evaluateJavaScript("document.querySelector('output').textContent") as? String == "Units × 39" }
    }

    static func library(_ file:URL, url:String, expected:String? = nil) throws -> ProgramDependency {
        let bytes = try Data(contentsOf:file)
        let asset = try BoundResource(data:bytes,mime:nil)
        var observed = RequestObservations()
        _ = try observed.retainPublicFile(asset,source:url)
        return try observed.dependencies([["url":url,"sha256":expected ?? asset.digest]])[0]
    }

    static func pictures(vertical:Bool = false, shrink:Bool = false) throws -> ProjectProgram {
        #if arch(arm64)
        let file = "pillow-11.3.0-cp313-cp313-macosx_11_0_arm64.whl"
        let remote = "https://files.pythonhosted.org/packages/f9/0e/37d7d3eca6c879fbd9dba21268427dffda1ab00d4eb05b32923d4fbe3b12/"
        let digest = "7db51d222548ccfd274e4572fdbf3e810a5e66b00608862f947b163e613b67dd"
        #else
        let file = "pillow-11.3.0-cp313-cp313-macosx_10_13_x86_64.whl"
        let remote = "https://files.pythonhosted.org/packages/01/f4/91d5b3ffa718df2f53b0dc109877993e511f4fd055d7e9508682e8aba092/"
        let digest = "ec1ee50470b0d050984394423d96325b744d55c701a439d2bd66089bff963d3c"
        #endif
        let dependency = try library(URL(fileURLWithPath:".local/runtime-cache/"+file),url:remote+file,expected:digest)
        let code = """
        import sys
        from PIL import Image
        images=[Image.open(p).convert('RGBA') for p in sys.argv[1:]]
        vertical=\(vertical ? "True":"False")
        if vertical: images=[im.resize((6,round(im.height*6/im.width))) for im in images]
        w,h=zip(*(im.size for im in images))
        out=Image.new('RGBA',(max(w),sum(h)+len(h)-1) if vertical else (sum(w),max(h)))
        pos=0
        for im in images:
            out.paste(im, (0,pos) if vertical else (pos,(out.height-im.height)//2))
            pos+=im.height+1 if vertical else im.width
        out.save('combined.png')
        """
        let setup = "from PIL import Image\nfrom io import BytesIO\nim=Image.open(BytesIO(next(iter(files.values()))))\nim.load()"
        var steps:[ProjectProgram.Step] = [.init(op:.python,code:code,filename:"combined.png",setup:setup,
            checks:[["requirement":"Readable nonempty pixels","expression":"im.width>0 and im.height>0 and im.format=='PNG'"]],dependencies:[dependency])]
        if shrink {
            steps.append(.init(op:.python,code:"import sys\nfrom PIL import Image\nim=Image.open(sys.argv[1]).convert('RGB')\nim.thumbnail((10,1000))\nim.save('output.jpeg')",
                               filename:"output.jpeg",setup:setup,checks:[["requirement":"JPEG no wider than 10","expression":"im.width<=10 and im.format=='JPEG'"]],dependencies:[dependency]))
        }
        return ProjectProgram(source:.images,steps:steps,button:"Combine")
    }

    static func typesetting() throws -> ProjectProgram {
        let script = try library(URL(fileURLWithPath:"Tests/Fixtures/formula-renderer.js"),url:"https://fixture.invalid/renderer-3.2.2.js")
        return ProjectProgram(source:.field,steps:[
            .init(op:.transform,code:"return {state:{text:orvletTypeset(input.text)}}",dependencies:[script]),
            .init(op:.python,code:"open('output.svg','w').write(inputs['text'])",filename:"output.svg",
                  setup:"from xml.etree import ElementTree as ET\nroot=ET.fromstring(files['output.svg'])",
                  checks:[["requirement":"Valid vector paths","expression":"root.tag.endswith('svg') and len(root.findall('.//{*}path'))>0"]])
        ],button:"Render",label:"TeX",sample:"a+b")
    }
}
#endif
