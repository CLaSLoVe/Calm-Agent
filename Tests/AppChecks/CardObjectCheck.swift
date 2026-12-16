#if DEBUG
import AppKit
import WebKit

@MainActor enum CardObjectCheck {
    typealias Check = HostToolCheck.Check
    typealias Row = [String:Any]

    static func withCard(_ model:AppModel, _ surface:TaskSurface, _ body:(UUID,UUID,WKWebView,AppDelegate) async throws -> Void) async throws {
        let launcher = GoalProtocolCheck.launcher(model), id = UUID()
        defer {
            model.removePresentation(id)
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
        }
        let result = try model.commitTaskSurface(surface,id:id,ticket:nil)
        model.hideCommandPanel(restoreFocus:false)
        model.detachTask(id,at:NSPoint(x:-16000,y:-16000))
        let web = try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:launcher,containing:[])
        try await GoalProtocolCheck.waitFor { model.projectMounts.allObjects.contains { $0.id == id && $0.view === web && $0.ready() } }
        model.activeRequest = TaskRequestContext(input:"Change the selected part",receivedAt:.now,startPolicy:.taskFirst,submittedTaskID:id)
        try await body(id,result,web,launcher)
    }

    static func inspect(_ model:AppModel,_ id:UUID) async throws -> [Row] {
        let answer = try await model.agent.execute("inspect_results",["objectsFor":id.uuidString])
        guard let list = answer["objects"] as? [Row], !list.isEmpty else { throw AppError.message("No mounted objects were observed") }
        return list
    }

    static func operate(_ model:AppModel, _ id:UUID, _ result:UUID, _ object:Row,
                        _ action:String, _ fields:[String:String]) async throws -> Row {
        guard let handle = object["object"] as? String else { throw PipelineFailure.interpretation }
        return try await model.agent.execute("operate_result",["result":result.uuidString,"view":id.uuidString,
            "object":handle,"action":action,"fields":fields])
    }

    static func drag(_ web:WKWebView, _ selector:String, from:NSPoint, to:NSPoint,
                     receiving:(() -> Bool)? = nil) async throws {
        guard let window = web.window, let box = try await web.callAsyncJavaScript("""
            const el = document.querySelector(selector);
            el.scrollIntoView({block:'nearest',behavior:'instant'});
            const b=el.getBoundingClientRect();
            return [b.x,b.y,b.width,b.height];
            """,arguments:["selector":selector],in:nil,contentWorld:CardObjects.world) as? [Double],
              box.count == 4,box[2] > 0,box[3] > 0 else { throw AppError.message("No visible drag target " + selector) }
        func event(_ type:NSEvent.EventType,_ position:NSPoint) throws -> NSEvent {
            let x=box[0]+box[2]*position.x,y=box[1]+box[3]*position.y
            let point=web.convert(NSPoint(x:x,y:web.isFlipped ? y : web.bounds.height-y),to:nil)
            guard let e=NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],
                timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                context:nil,eventNumber:1,clickCount:1,pressure:1) else { throw PipelineFailure.execution }
            return e
        }
        web.mouseDown(with:try event(.leftMouseDown,from))
        defer { if let up=try? event(.leftMouseUp,to) { web.mouseUp(with:up) } }
        _ = try await web.evaluateJavaScript("true")
        web.mouseDragged(with:try event(.leftMouseDragged,to))
        if let receiving { try await GoalProtocolCheck.waitFor { receiving() } }
        else { _ = try await web.evaluateJavaScript("true") }
    }

    static func receive(_ web:WKWebView,_ selector:String) async throws -> (URL,Data,String?) {
        guard let view=web as? CardObjectView else { throw PipelineFailure.presentation }
        let receiver = NSPasteboard.withUniqueName()
        defer { view.objects.receiveDrag=nil; receiver.releaseGlobally() }
        view.objects.receiveDrag = { item in _ = receiver.writeObjects([item]) }
        try await drag(web,selector,from:NSPoint(x:0.35,y:0.5),to:NSPoint(x:0.75,y:0.5)) {
            receiver.string(forType:.fileURL) != nil
        }
        guard let url = (receiver.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL])?.first
        else { throw AppError.message("No file reached the receiving pasteboard") }
        let data=try Data(contentsOf:url)
        if url.pathExtension == "png", receiver.data(forType:.png) != data || NSImage(pasteboard:receiver) == nil {
            throw AppError.message("The drag image and the file differ")
        }
        return (url,data,receiver.string(forType:.string))
    }

    static func note(_ model:AppModel,_ check:Check) async throws {
        let surface = try EverydayCard.note.surface(title:"Field log",chinese:false)
        try await withCard(model,surface) { id,result,web,_ in
            try await CardAppProbe.click(web,"textarea")
            _ = try await web.evaluateJavaScript("""
                const f=document.querySelector('textarea'); f.value='Local specimen 123';
                f.dispatchEvent(new Event('input',{bubbles:true})); f.setSelectionRange(6,14);true
                """)
            try await GoalProtocolCheck.waitFor { model.work.artifact(result)?.values["body"] == "Local specimen 123" }
            let objects = try await inspect(model,id)
            try check(!JSONText.encode(objects).contains("specimen") && objects.first?["start"] as? Int == 6,
                "The built-in note exposes the current selection without disclosing the text")
            let applied = try await operate(model,id,result,objects[0],"replace",["text":"sample"])
            try check(applied["verified"] as? Bool == true,"The tool dispatcher verifies the visible replacement")
            try await GoalProtocolCheck.waitFor { model.work.artifact(result)?.values["body"] == "Local sample 123" }
            let prior = try await inspect(model,id)
            _ = try await web.evaluateJavaScript("f.setSelectionRange(0,5);true")
            let rejected = try await operate(model,id,result,prior[0],"replace",["text":"wrong"])
            try check(rejected["operationPerformed"] as? Bool == false,"A changed text selection rejects a delayed replacement")
            try CardAppProbe.press(web,key:"r",code:15)
            try await GoalProtocolCheck.waitFor { model.work.artifact(result)?.values["body"] == "r sample 123" }
            _ = try await web.evaluateJavaScript("document.execCommand('undo')")
            do {
                try await GoalProtocolCheck.waitFor {
                    guard model.work.artifact(result)?.values["body"] == "Local sample 123" else { return false }
                    return try await web.evaluateJavaScript("f.value") as? String == "Local sample 123"
                }
            } catch {
                let observed=try await web.evaluateJavaScript("f.value") as? String
                throw AppError.message("Undo after keystroke: \(observed ?? "-") / \(model.work.artifact(result)?.values["body"] ?? "-")")
            }
            try check(model.work.view(id)?.selected == result,"Manual edit → agent change → manual edit and undo keep one note and result")
            try CardAppProbe.press(web,key:"z",code:6,flags:.command)
            try await GoalProtocolCheck.waitFor { model.work.artifact(result)?.values["body"] == "Local specimen 123" }
            try CardAppProbe.press(web,key:"z",code:6,flags:[.command,.shift])
            try await GoalProtocolCheck.waitFor { model.work.artifact(result)?.values["body"] == "Local sample 123" }
            try check(model.work.view(id)?.selected==result,"Undo and redo cross the agent replacement as one step")
            try await CardAppProbe.click(web,"button")
            try await GoalProtocolCheck.waitFor { model.work.artifact(result)?.values["body"] == "" }
            _ = try await web.evaluateJavaScript("document.execCommand('undo')")
            try await GoalProtocolCheck.waitFor { model.work.artifact(result)?.values["body"] == "Local sample 123" }
            let body = try await web.evaluateJavaScript("f.value") as? String
            try check(body=="Local sample 123","The built-in clear action participates in WebKit undo")
            _ = try await web.evaluateJavaScript("f.setSelectionRange(6,12);true")
            let target=try await inspect(model,id)
            var approvals=0
            OperationReview.checkConsent={ _ in approvals+=1; return true }
            let receipt=try await operate(model,id,result,target[0],"transform",["code":"return {state:{text:input.text.toUpperCase()}}"])
            try await GoalProtocolCheck.waitFor { model.work.artifact(result)?.values["body"]=="Local SAMPLE 123" }
            try check(receipt["verified"] as? Bool == true && approvals==0 && !JSONText.encode(receipt).contains("SAMPLE"),
                      "Local transformation only touches the selected text and returns no content or extra confirmation")
            _ = try await web.evaluateJavaScript("f.setSelectionRange(0,f.value.length);true")
            let fragment = try await inspect(model,id)
            let literal = "Alpha & <input>  β\n  Two lines"
            let update = try await operate(model,id,result,fragment[0],"replace",["text":literal])
            let actual = try await web.evaluateJavaScript("f.value") as? String
            try check(update["verified"] as? Bool == true && actual == literal,"A replacement preserves literal markup, line breaks, spacing and Unicode")
            model.preferences.set("ask",forKey:OperationReview.modeKey)
            let fresh=try await inspect(model,id)
            _ = try await operate(model,id,result,fresh[0],"select",["start":"0","end":"5"])
            try check(approvals==1,"A user-selected ask policy applies to a live object edit")
            let previous=try await inspect(model,id)
            model.activeRequest=TaskRequestContext(input:"Another request",receivedAt:.now,startPolicy:.taskFirst,submittedTaskID:id)
            let invalid=try await operate(model,id,result,previous[0],"replace",["text":"Invalid"])
            try check(invalid["operationPerformed"] as? Bool==false && approvals==1,"A new request cannot reuse a handle for the same view")
        }
    }

    static func render(_ web:WKWebView,_ name:String) async throws {
        guard let folder=ProcessInfo.processInfo.environment["ORVLET_OBJECT_REPORT"] else { return }
        let image=try await web.takeSnapshot(configuration:nil)
        guard let bitmap=image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)),
              let png=bitmap.representation(using:.png,properties:[:]) else { throw PipelineFailure.presentation }
        try png.write(to:URL(fileURLWithPath:folder).appendingPathComponent(name+".png"))
    }

    static func conversation(_ model:AppModel,_ check:Check) async throws {
        let app=CardProgram(html:"""
            <div id="range" tabindex="0" data-region style="width:200px;height:80px;background:linear-gradient(90deg,#4777ab,#499f92)"></div>
            <output>Ready</output>
            """,script:"""
            const range=document.querySelector('#range');
            range.addEventListener('regionchange',e=>{document.querySelector('output').value=e.detail.x+' / '+e.detail.width});
            """,checks:[.init(selector:"output",visibleText:"Ready")])
        let surface=TaskSurface(title:"Time range",markup:try app.markup(),fields:[],actions:[],state:[:])
        try await withCard(model,surface) { id,result,web,launcher in
            try await drag(web,"#range",from:NSPoint(x:0.99,y:0.5),to:NSPoint(x:0.49,y:0.5))
            let observation=try await inspect(model,id)
            guard let width=observation.first?["width"] as? Int,abs(width-100)<3 else { throw AppError.message("No edge resize") }
            model.activeRequest=nil
            model.openTaskConversation(id)
            var steps=0, decisions=0, privateData=false, hasView=false, hasOperation=false
            model.commandUnderstandingCheck = { _ in
                decisions += 1
                return #"{"action":"task","target":"t0","deliveries":[{"result":"Move the time window","evidence":"project","target":"t0"}]}"#
            }
            model.agent.completionOverride = { turns in
                steps += 1
                let contents=turns.compactMap { $0["content"] as? String }
                privateData = privateData || contents.contains(where:{ $0.contains("linear-gradient(") || $0.contains("document.querySelector('#range')") })
                hasView = hasView || contents.contains(where: { $0.contains(id.uuidString) })
                let tool:String,args:Row
                if steps==1 {
                    tool="inspect_results"
                    args=["objectsFor":id.uuidString]
                } else {
                    guard steps==2, let run=RequestRun.current,let text=turns.last(where:{$0["role"] as? String=="tool"})?["content"] as? String,
                          let reply=try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? Row,
                          let rows=reply["objects"] as? [Row],let row=rows.first,let actual=row["width"] as? Int,
                          let height=row["height"] as? Int,actual==width,let handle=row["object"] as? String,
                          let key=reply["result"] as? String, key==result.uuidString else { throw PipelineFailure.execution }
                    hasOperation=run.agent.modelMenu(run.agent.offeredTools(for:run.agent.requestIntent)).contains {
                        ($0["function"] as? Row)?["name"] as? String == "operate_result"
                    }
                    tool="operate_result"
                    args=["object":handle,"result":key,"action":"setRegion","fields":["x":"10","y":"0","width":String(actual),"height":String(height)],"goal":0,"complete":true]
                }
                return ["tool_calls":[RequestStep(tool:tool,arguments:JSONText.encode(args)).call]]
            }
            try await GoalProtocolCheck.enter("把选中的时间范围向右平移十格，保留宽度。",model:model,launcher:launcher)
            for run in model.commandRuns { await run.job?.value }
            let value=try await web.evaluateJavaScript("document.querySelector('output').value") as? String
            let receipt=model.messages.last?.receipt.flatMap { model.work.snapshot.goals[$0.goal]?.status }
            guard decisions==1, steps==2, receipt == .completed, value=="10 / \(width)",hasOperation,hasView,!privateData else {
                let trace=(model.preferences.array(forKey:"diagnostics.v1") as? [Row] ?? []).suffix(8).map { event in
                    ["event","name","stage","fieldPath","reasonCode"].compactMap { event[$0] as? String }.joined(separator:" ")
                }
                throw AppError.message("Conversation \(decisions)/\(steps), value=\(value ?? "-"), receipt=\(String(describing:receipt)) view=\(hasView) action=\(hasOperation) code=\(privateData) \(model.messages.last?.text.prefix(120) ?? "-") \(trace)")
            }
            try check(model.work.view(id)?.selected == result && web.window?.isVisible==true,"Composer submission with fixture decisions reads the manually resized range and changes the same live object, with a completed receipt and no app code")
            model.hideCommandPanel(restoreFocus:false)
            try await CardAppProbe.click(web,"#range",x:0.25,y:0.5)
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.activeElement.id") as? String=="range" }
            try CardAppProbe.press(web,key:"\u{f703}",code:124,flags:[.function,.numericPad])
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('output').value") as? String == "11 / \(width)" }
            try CardAppProbe.press(web,key:"z",code:6,flags:.command)
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('output').value") as? String == "10 / \(width)" }
            try check(steps==2 && decisions==1,"Arrow adjustment and undo after the command do not invoke the model")
        }
    }

    static func results(_ model:AppModel,_ check:Check) async throws {
        let surface = try EverydayCard.units.surface(title:"Distance",chinese:false)
        try await withCard(model,surface) { _,result,web,_ in
            try await CardAppProbe.click(web,"[data-action=calculate]")
            try await GoalProtocolCheck.waitFor { model.work.artifact(result)?.values["answer"]?.contains("mi") == true }
            let answer=model.work.artifact(result)?.values["answer"]
            try await GoalProtocolCheck.waitFor {
                try await web.evaluateJavaScript("document.querySelector('[data-bind=answer]').innerText") as? String == answer
            }
            let origin=web.window?.frame.origin
            try await render(web,"units")
            let (_,data,text)=try await receive(web,"[data-bind=answer]")
            try check(text==answer && String(data:data,encoding:.utf8)==answer && web.window?.frame.origin==origin,
                "The shared built-in output drags the calculated value in text and file formats without moving the window")
        }
    }

    static func list(_ model:AppModel,_ check:Check) async throws {
        var surface = try EverydayCard.checklist.surface(title:"Instruments",chinese:false)
        surface.state["rows"] = #"[{"name":"Drum","done":false},{"name":"Flute","done":false}]"#
        try await withCard(model,surface) { id,result,web,_ in
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelectorAll('li').length") as? Int == 2 }
            try await drag(web,"li",from:NSPoint(x:0.02,y:0.5),to:NSPoint(x:0.02,y:1.7))
            @MainActor func first() -> String? {
                guard let data=model.work.artifact(result)?.values["rows"]?.data(using:.utf8),
                      let rows=try? JSONSerialization.jsonObject(with:data) as? [Row] else { return nil }
                return rows.first?["name"] as? String
            }
            try await GoalProtocolCheck.waitFor { first()=="Flute" }
            try await render(web,"checklist")
            try await CardAppProbe.click(web,"li input[type=text]")
            let handle=try await inspect(model,id)
            try await CardAppProbe.click(web,"li:last-child input[type=text]")
            let stale=try await operate(model,id,result,handle[0],"replace",["text":"Wrong field"])
            try check(stale["operationPerformed"] as? Bool==false,"Changing the focused list item invalidates pending edits")
            try await CardAppProbe.click(web,"li input[type=text]")
            _ = try await web.evaluateJavaScript("document.querySelector('li input[type=text]').select();true")
            let objects=try await inspect(model,id)
            guard let selected=objects.first(where: { $0["focused"] as? Bool == true }) else { throw PipelineFailure.targetUnavailable }
            let response=try await operate(model,id,result,selected,"replace",["text":"Viola"])
            try await GoalProtocolCheck.waitFor { first()=="Viola" }
            try check(response["verified"] as? Bool==true && objects.count==3,
                "A row drag reorders the stored list. Editing its text stays on the chosen item")
        }
    }

    static func files(_ model:AppModel,_ check:Check) async throws {
        let app=CardProgram(html:"""
            <textarea>Keep</textarea><input id="data" type="file" accept=".txt">
            <a download="readings.txt">Download</a><output>Ready</output>
            """,script:"""
            const el=document.querySelector('#data'),output=document.querySelector('output'),link=document.querySelector('a');
            let changes=0;
            el.onchange=async()=>{const text=await el.files[0].text();link.href=URL.createObjectURL(new Blob([text]));output.value=(++changes)+' '+text};
            """,checks:[.init(selector:"output",visibleText:"Ready")])
        let surface=TaskSurface(title:"Lab notes",markup:try app.markup(),fields:[],actions:[],state:[:])
        try await withCard(model,surface) { id,_,web,launcher in
            guard let session=web.uiDelegate as? CardAppSession,let window=web.window else { throw PipelineFailure.presentation }
            let input=try AttachmentDrag.stage(name:"Data.txt") { try Data("one".utf8).write(to:$0) }
            let board=NSPasteboard.withUniqueName()
            defer { board.releaseGlobally(); try? FileManager.default.removeItem(at:input.deletingLastPathComponent()) }
            session.chooseTestFiles={ [input] }
            try await CardAppProbe.click(web,"input")
            func output() async throws -> String? { try await web.evaluateJavaScript("document.querySelector('output').value") as? String }
            try await GoalProtocolCheck.waitFor { try await output()=="1 one" }
            try Data("two".utf8).write(to:input)
            try check(model.handleAttachmentDrop([input],to:id,inCard:true),"The mounted card accepts a file drop")
            try await GoalProtocolCheck.waitFor { try await output()=="2 two" }
            try Data("three".utf8).write(to:input)
            guard board.writeObjects([input as NSURL]),window.makeFirstResponder(web),
                  let event=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:1,windowNumber:window.windowNumber,
                        context:nil,characters:"v",charactersIgnoringModifiers:"v",isARepeat:false,keyCode:9),
                  launcher.handleAttachmentKey(event,from:board) else { throw PipelineFailure.presentation }
            try await GoalProtocolCheck.waitFor { try await output()=="3 three" }
            let (file,actual,_)=try await receive(web,"a[download]")
            try check(actual==Data("three".utf8) && file.lastPathComponent=="readings.txt" && model.attachments(for:id).isEmpty,
                "Picker, drop and file paste reach one change handler once each. Dragging the local Blob delivers its latest bytes")
            try await CardAppProbe.click(web,"textarea")
            board.clearContents()
            board.setString("private draft",forType:.string)
            try check(!launcher.handleAttachmentKey(event,from:board),"A focused editor keeps native text paste")
            guard let bridge=(web as? CardObjectView)?.objects else { throw PipelineFailure.presentation }
            try await GoalProtocolCheck.waitFor { bridge.editingText }
            board.clearContents()
            let rich=NSPasteboardItem()
            rich.setString("private draft",forType:.string)
            rich.setData(try CardAppCheck.sampleFrame().1,forType:.png)
            guard board.writeObjects([rich]) else { throw PipelineFailure.execution }
            try check(!launcher.handleAttachmentKey(event,from:board) && model.attachments(for:id).isEmpty,
                      "A text editor keeps a paste that offers both text and an image")
            bridge.testBoard=board
            let saved=input.deletingLastPathComponent().appendingPathComponent("saved.txt")
            bridge.chooseDestination={ _ in saved }
            try CardAppProbe.press(web,key:"s",code:1,flags:.command)
            try await GoalProtocolCheck.waitFor { (try? Data(contentsOf:saved)) == Data("Keep".utf8) }
            try check(board.string(forType:.string)=="private draft","Keyboard save writes and reads back the focused draft without changing the clipboard")
        }
    }

    static func image(_ model:AppModel,_ check:Check) async throws {
        let app = CardProgram(html:"""
            <input type="file" accept="image/*" id="open">
            <canvas id="plane" data-source="open" data-region data-preview="piece" style="display:block;width:240px"></canvas>
            <canvas id="piece" data-export="selection.png" style="width:96px"></canvas><output>Ready</output>
            """,script:"""
            const pick=document.querySelector('#open'); pick.onchange=()=>{document.querySelector('output').value=pick.files[0].type};
            """,checks:[.init(selector:"output",visibleText:"Ready")])
        let surface = TaskSurface(title:"Specimens",markup:try app.markup(),fields:[],actions:[],state:[:])
        try await withCard(model,surface) { id,result,web,launcher in
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            guard let window = web.window, window.makeFirstResponder(web),board.setData(try CardAppCheck.sampleFrame().1,forType:.png),
                  let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:1,
                      windowNumber:window.windowNumber,context:nil,characters:"v",charactersIgnoringModifiers:"v",isARepeat:false,keyCode:9),
                  launcher.handleAttachmentKey(event,from:board) else { throw PipelineFailure.presentation }
            try await GoalProtocolCheck.waitFor {
                try await web.evaluateJavaScript("document.querySelector('output').value==='image/png'") as? Bool == true || !model.attachments(for:id).isEmpty
            }
            try check(model.attachments(for:id).isEmpty,"Paste must reach the same image input as the picker, once, without a conversation attachment")
            try await GoalProtocolCheck.waitFor {
                try await web.evaluateJavaScript("document.querySelector('#piece').width===48") as? Bool == true
            }
            let objects=try await inspect(model,id)
            let size=JSONText.encode(objects).utf8.count
            try check(size < 512 && objects[0]["width"] as? Int == 48,"Image observation uses \(size) bytes of geometry and references, zero pixels")
            let applied=try await operate(model,id,result,objects[0],"setRegion",["x":"24","y":"0","width":"24","height":"24"])
            try check(applied["verified"] as? Bool == true,"A bound region operation updates the live selection")
            try await render(web,"selection")
            let (url,bytes,_)=try await receive(web,"#piece")
            guard let png=NSBitmapImageRep(data:bytes), let color=png.colorAt(x:4,y:8)?.usingColorSpace(.deviceRGB)
            else { throw PipelineFailure.presentation }
            try check(url.lastPathComponent=="selection.png" && png.pixelsWide==24 && png.pixelsHigh==24 && color.blueComponent > 0.9,
                "The native drag provides the selected blue pixels as a readable PNG file and image")
            let before=try await inspect(model,id)
            try await drag(web,"#plane",from:NSPoint(x:0.75,y:0.5),to:NSPoint(x:0.25,y:0.5))
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('#piece').getContext('2d').getImageData(4,8,1,1).data[0]>240") as? Bool == true }
            let rejected=try await operate(model,id,result,before[0],"setRegion",["x":"4","y":"0","width":"8","height":"4"])
            try check(rejected["operationPerformed"] as? Bool == false,"A real pointer move prevents a stale agent operation")
            let (_,red,_)=try await receive(web,"#piece")
            try check(red != bytes && NSBitmapImageRep(data:red)?.colorAt(x:4,y:8)?.usingColorSpace(.deviceRGB)?.redComponent ?? 0 > 0.9,
                "Dragging again reads the red selection after a local move")
            guard let bridge=(web as? CardObjectView)?.objects else { throw PipelineFailure.presentation }
            bridge.testBoard=board
            let generation=board.changeCount
            _ = try await web.evaluateJavaScript("document.querySelector('#piece').dispatchEvent(new KeyboardEvent('keydown',{key:'c',metaKey:true,bubbles:true}));true")
            try check(board.changeCount==generation,"Untrusted keyboard events cannot export content")
            try CardAppProbe.press(web,key:"c",code:8,flags:.command)
            try await GoalProtocolCheck.waitFor { board.changeCount != generation }
            try check(board.data(forType:.png)==red,"Copy and drag use the same selected PNG")
            let old=try await inspect(model,id)
            let input=try AttachmentDrag.stage(name:"Second.png") { try bytes.write(to:$0) }
            defer { try? FileManager.default.removeItem(at:input.deletingLastPathComponent()) }
            guard model.handleAttachmentDrop([input],to:id,inCard:true) else { throw PipelineFailure.execution }
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('#plane').width===24 && document.querySelector('#piece').width===24") as? Bool == true }
            let stale=try await operate(model,id,result,old[0],"setRegion",["x":"0","y":"0","width":"5","height":"5"])
            let (_,next,_)=try await receive(web,"#piece")
            try check(stale["operationPerformed"] as? Bool==false && NSBitmapImageRep(data:next)?.colorAt(x:4,y:8)?.usingColorSpace(.deviceRGB)?.blueComponent ?? 0 > 0.9,
                "A new input invalidates previous handles, pixels and undo history")
        }
    }
}
#endif
