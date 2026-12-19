#if DEBUG
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor enum CardExchangeCheck {
    typealias Check=HostToolCheck.Check

    static func collections(_ model:AppModel,_ check:Check) async throws {
        func collection(_ name:String) -> SideTask {
            var task=SideTask(id:UUID(),kind:.result,title:name)
            task.attachmentCollection=true
            task.collectionDesign=CollectionDesign(columns:2,tileHeight:94,showNames:true)
            return task
        }
        let a=collection("Landforms"), b=collection("Signals")
        model.sideTasks=[a,b]
        let board=NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func bytes(_ shade:String) -> Data {
            Data("<svg xmlns='http://www.w3.org/2000/svg' width='108' height='76'><rect width='108' height='76' fill='\(shade)'/><circle cx='38' cy='38' r='23' fill='#d1eee7'/></svg>".utf8)
        }
        func input(_ data:Data,_ name:String,_ type:UTType) async throws -> AttachmentStore.Input {
            let p=NSItemProvider()
            p.suggestedName=name
            p.registerDataRepresentation(forTypeIdentifier:type.identifier,visibility:.all) { done in done(data,nil); return nil }
            return try await CardExchange.read(p)
        }
        let left=bytes("#364775"),right=bytes("#537d78")
        let csv=Data("x,µm\nA,\nB,12\n".utf8)
        let png=try CardAppCheck.sampleFrame().1
        func all(_ card:SideTask)->[LocalAttachment] { model.attachments(for:card.id) }
        func exact(_ item:LocalAttachment,_ data:Data) throws -> Bool { try Data(contentsOf:model.attachmentURL(item))==data }
        let incoming=try await [input(left,"same.svg",.svg),input(csv,"calibration.csv",.commaSeparatedText),input(png,"scan.png",.png)]
        try check(model.handleInputDrop(incoming,to:a.id,inCard:false) && all(a).map(\.name)==["same.svg","calibration.csv","scan.png"] &&
            (try exact(all(a)[0],left)) && (try exact(all(a)[1],csv)) && (try exact(all(a)[2],png)),
            "Real data-only SVG, CSV and PNG providers preserve all suggested names, types and bytes")
        try check(model.handleInputDrop([try await input(right,"same.svg",.svg)],to:b.id,inCard:false),"Another collection accepts a same-name vector")
        let l=try await CardExchange.read(model.dragAttachment(all(a)[0],from:a.id))
        let r=try await CardExchange.read(model.dragAttachment(all(b)[0],from:b.id))
        try check(model.handleInputDrop([l],to:b.id,inCard:false) && model.handleInputDrop([r],to:a.id,inCard:false) &&
            all(b).count==2 && all(a).count==4 && (try exact(all(b)[1],left)) && (try exact(all(a)[3],right)) &&
            all(a)[0].id != all(b)[1].id, "Two native card exporters deliver independent, same-name originals in both directions")
        try check(model.handleInputDrop([.image(left)],to:b.id,inCard:false) && all(b)[2].name.hasSuffix(".svg") &&
            (try exact(all(b)[2],left)),"An anonymous SVG uses verified vector decoding even without UTI or filename")
        let previous=model.attachmentDrafts
        let bad=try await input(Data("not an image".utf8),"broken.svg",.svg)
        try check(!model.handleInputDrop([incoming[2],bad,incoming[1]],to:b.id,inCard:false) && previous==model.attachmentDrafts &&
            model.attachmentIssue?.message.contains("broken.svg")==true && (try model.attachmentStore.load())==previous,
            "A corrupt middle item is identified and rejects the batch without a partial write")
        try check(model.copyAttachment(all(a)[0],to:board,target:a.id) && board.data(forType:ClipboardFormat.svg.type)==left &&
            NSImage(pasteboard:board) != nil && model.handleAttachmentPaste(from:board,to:b.id) && all(b).count==4 &&
            all(b).last?.name=="same.svg" && (try exact(all(b)[3],left)),
            "A named original plus clipboard image preview imports once and retains the SVG")
        try check(model.undoTransfer(b.id) && model.attachmentDrafts==previous && model.undoTransfer(b.id,redo:true) &&
            (try exact(all(b)[3],left)) && model.undoTransfer(b.id),"Undo and redo of an import restore exact file data")
        model.selectAttachment(all(a)[0],owner:a.id,extend:false)
        model.selectAttachment(all(a)[1],owner:a.id,extend:true)
        let selected=try await CardExchange.read(model.dragAttachment(all(a)[0],from:a.id))
        try check(model.handleInputDrop([selected],to:a.id,inCard:false,reorder:true) &&
            all(a).suffix(2).map(\.name)==["same.svg","calibration.csv"] && model.undoTransfer(a.id) && model.attachmentDrafts==previous,
            "One selection can be reordered and restored without making duplicate items")
        let batch=AttachmentBatch(owner:a.id,items:Array(all(a).prefix(2)))
        model.startBatch(batch,move:true)
        model.endHandoff()
        try check(previous==model.attachmentDrafts,"Cancelling a pending move writes nothing")
        model.startBatch(batch,move:true)
        model.placeHandoff(to:b.id,before:all(b)[1].id,composer:false,in:nil)
        let moved=model.attachmentDrafts
        try check(all(a).count==2 && Array(all(b)[1...2])==batch.items && model.undoTransfer(b.id) && previous==model.attachmentDrafts &&
            model.undoTransfer(a.id,redo:true) && moved==model.attachmentDrafts && (try model.attachmentStore.load())==moved,
            "A two-card group move, undo from the destination and redo from the source each commit one manifest")
        model.startSpring(a.id)
        try await GoalProtocolCheck.waitFor { !model.collapsed && model.selectedTaskID==a.id }
        model.finishSpring(a.id,accept:false)
        try await GoalProtocolCheck.waitFor { model.collapsed }
        try check(model.attachmentDrafts==moved,"Hover temporarily opens the intended card and leaving it restores the compact view without writing")
        let reopened=AttachmentStore(defaults:model.preferences,desktop:false)
        try check(try reopened.load()==moved && Data(contentsOf:reopened.url(batch.items[1]))==csv,
            "Reopening the store preserves order, object IDs and CSV contents")
        if let folder=ProcessInfo.processInfo.environment["ORVLET_OBJECT_REPORT"] {
            model.attachmentSelection=AttachmentBatch(owner:b.id,items:[all(b)[0],all(b)[2]])
            let host=NSHostingView(rootView:HStack(spacing:16) {
                AttachmentCollectionView(model:model,id:a.id)
                AttachmentCollectionView(model:model,id:b.id)
            }.frame(width:700,height:380).background(.white).environment(\.colorScheme,.light))
            host.sizingOptions=[]
            let panel=NSPanel(contentRect:NSRect(x:-16000,y:-16000,width:700,height:380),styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
            panel.contentView=host;panel.orderBack(nil)
            defer { panel.orderOut(nil) }
            try await Task.sleep(for:.milliseconds(450))
            host.layoutSubtreeIfNeeded()
            guard let rep=host.bitmapImageRepForCachingDisplay(in:host.bounds) else { throw PipelineFailure.presentation }
            host.cacheDisplay(in:host.bounds,to:rep)
            try rep.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:folder).appendingPathComponent("collections.png"))
        }
    }


    static func vectorPorts(_ model:AppModel,_ check:Check) async throws {
        let app=CardProgram(html:"""
        <input type="file" id="original" accept="image/*">
        <input type="file" id="bitmap" accept="image/png">
        <output>Ready</output>
        """,script:"""
        for(const input of document.querySelectorAll('input')) {
          input.onchange=()=>{document.querySelector('output').value=input.files[0].name};
        }
        """,checks:[.init(selector:"output",visibleText:"Ready")])
        let surface=TaskSurface(title:"Vector ports",markup:try app.markup(),fields:[],actions:[],state:[:])
        try await CardObjectCheck.withCard(model,surface) { id,_,web,launcher in
            let bytes=Data("<svg xmlns='http://www.w3.org/2000/svg' width='90' height='60'><rect width='90' height='60' fill='#2e5261'/></svg>".utf8)
            let first=CardRepresentation(name:"shore.svg",type:"image/svg+xml",bytes:bytes)
            let inputs:[AttachmentStore.Input]=[.representations([first])]
            guard let view=web as? CardObjectView,let window=web.window else { throw PipelineFailure.presentation }
            for name in ["original","bitmap"] {
                let mime=name=="original" ? "image/svg+xml" : "image/png"
                let filename=name=="original" ? "shore.svg" : "shore.png"
                let metadata=try CardAppSession.metadata(inputs,choices:[[first]])
                let result=try await web.callAsyncJavaScript("""
                    const input=document.getElementById(name), b=input.getBoundingClientRect();
                    const point=[b.x+b.width/2,b.y+b.height/2];
                    return [...point,cardObjects.preview(point,metadata)];
                    """,arguments:["name":name,"metadata":metadata],in:nil,contentWorld:CardObjects.world)
                guard let hit=result as? [Any],let x=hit.first as? Double,let y=hit[1] as? Double else { throw PipelineFailure.presentation }
                try check(hit[2] as? String==(name=="original" ? "copy":"raster"),"Drop feedback predicts \(filename) before accepting any content")
                if name=="bitmap" { try await CardObjectCheck.render(web,"raster-choice") }
                let p=view.convert(CGPoint(x:x*view.pageZoom,y:view.isFlipped ? y*view.pageZoom : view.bounds.height-y*view.pageZoom),to:nil)
                let pick=await view.objects.freezeDrop([x,y])?.value
                guard let pick,pick>0,model.handleInputDrop(inputs,to:id,inCard:true,at:p,in:window,pick:pick) else { throw PipelineFailure.presentation }
                try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('output').value") as? String==filename }
                let verified=try await web.callAsyncJavaScript("""
                    const file=document.getElementById(name).files[0];
                    if(file.name!==filename||file.type!==mime)return false;
                    if(mime==='image/svg+xml')return await file.text()===source;
                    const image=await createImageBitmap(file);
                    return image.width>0 && image.width/image.height>1.49;
                    """,arguments:["name":name,"mime":mime,"filename":filename,"source":String(decoding:bytes,as:UTF8.self)],
                    in:nil,contentWorld:.page) as? Bool
                try check(verified==true,"\(filename) contains the negotiated format and a usable picture")
            }
            model.openNewTask()
            try await GoalProtocolCheck.waitFor { model.commandPanelVisible }
            let count=model.sideTasks.count, target=model.commandAttachmentTarget
            let accepted=model.handleInputDrop([.clipboardText("Field notes — 4.7")],to:target,inCard:false,in:launcher.commandPanel,composer:true)
            try await GoalProtocolCheck.waitFor { model.command.contains("Field notes — 4.7") }
            try check(accepted && model.commandRuns.isEmpty && model.sideTasks.count==count && model.attachments(for:target).isEmpty,
                      "Dropping literal text onto the real command panel creates only a draft")
            model.hideCommandPanel(restoreFocus:false)
        }
    }

    static func lists(_ model:AppModel,_ check:Check) async throws {
        let app=CardProgram(html:"""
          <main><section id="low" data-reorder="lane"><div tabindex="0" data-record="s2"><span data-grip>↕</span><output data-export="sample.txt">Granite</output></div></section>
          <section id="high" data-reorder="lane"></section></main>
          """,script:"""
          const low=document.querySelector('#low'), high=document.querySelector('#high');
          const move=e=>{save({left:low.innerText,right:high.innerText})};
          low.addEventListener('reorder',move);high.addEventListener('reorder',move);
          """,css:"main{display:flex;gap:12px}section{background:var(--soft);padding:8px;flex:1;min-height:65px}[data-grip]{display:inline-block;width:32px}",
          checks:[.init(selector:"output",visibleText:"Granite")])
        let surface=TaskSurface(title:"Samples",markup:try app.markup(),fields:[],actions:[],state:["left":"Granite","right":""])
        try await CardObjectCheck.withCard(model,surface) { _,result,web,_ in
            @MainActor func moved()->Bool { model.work.artifact(result)?.values["right"]?.contains("Granite")==true }
            try await CardAppProbe.click(web,"[data-grip]")
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("!!document.querySelector('[data-ferrila-selected]')") as? Bool==true }
            try await CardAppProbe.click(web,"#high")
            try await GoalProtocolCheck.waitFor { moved() }
            try CardAppProbe.press(web,key:"z",code:6,flags:.command)
            try await GoalProtocolCheck.waitFor { !moved() }
            try CardAppProbe.press(web,key:"z",code:6,flags:[.command,.shift])
            try await GoalProtocolCheck.waitFor { moved() }
            let (_,data,_)=try await CardObjectCheck.receive(web,"#high output")
            try check(data==Data("Granite".utf8) && moved(),"A click-selected grip moves across related lists, undoes and redoes, while dragging the result exports a copy")
        }
    }

    static func programs(_ model:AppModel,_ check:Check) async throws {
        let log=CardProgram(html:"""
            <output id="reading" data-link="reading">17 μm</output><button id="next">Next</button>
            <table data-export="survey.json"><thead><tr><th>Core</th><th>Δ (mm)</th><th data-private>Owner</th></tr></thead>
            <tbody><tr data-record="k7"><td>P,7</td><td>3</td><td>secret</td></tr>
            <tr data-record="k8"><td>R</td><td></td><td>private</td></tr>
            <tr hidden><td>hidden</td><td>123</td><td>unused</td></tr>
            <tr data-record="k9"><td>Ω</td><td>−0.1</td><td>other</td></tr></tbody></table>
            <output id="address" data-export="reference.txt" data-type="text/uri-list">https://example.invalid/transect</output>
            """,script:"""
            const reading=document.querySelector('#reading');reading.value=state.reading;
            document.querySelector('#next').onclick=async()=>{const value=(parseInt(state.reading)+1)+' μm';await save({reading:value});reading.value=value};
            """,css:"table {width:100%;text-align:left;margin:12px 0} td,th {padding:5px} #reading{padding:6px 12px}",
            checks:[.init(selector:"output",visibleText:"17 μm")])
        let receiver=CardProgram(html:"""
            <div id="a" data-receive="one" data-accept="application/json" data-effect="replace">JSON</div>
            <div id="b" data-receive="two" data-accept="text/csv" data-effect="replace">CSV</div>
            <div id="c" data-receive="three" data-accept="text/plain">Reading</div>
            <div data-record="k8">R</div><div data-record="different">R</div>
            <input id="url" type="url" aria-label="Reference" placeholder="URL">
            <textarea id="notes" aria-label="Notes"></textarea>
            """,script:"""
            receiveAt("two",async ([file])=>{const text=await file.text();if(!text.includes('Core'))throw Error();return text});
            for (const el of document.querySelectorAll('[data-receive]')) {
              const draw=()=>el.innerText=state[el.dataset.receive]||el.id;
              draw();el.addEventListener('cardreceive',draw);
            }
            """,css:"[data-receive] {margin:6px;padding:8px;border-radius:7px;background:var(--soft);white-space:pre-wrap;overflow-wrap:anywhere} [data-record]{display:inline-block;padding:4px 12px}",
            checks:[.init(selector:"#c",visibleText:"c")])
        let first=TaskSurface(title:"Strata",markup:try log.markup(),fields:[],actions:[],state:["reading":"17 μm"])
        let second=TaskSurface(title:"Survey",markup:try receiver.markup(),fields:[],actions:[],state:["one":"","two":"","three":""])
        let board=NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await CardObjectCheck.withCard(model,first) { source,_,web,launcher in
            let id=UUID(), result=try model.commitTaskSurface(second,id:id,ticket:nil)
            defer { model.removePresentation(id) }
            model.hideCommandPanel(restoreFocus:false)
            model.detachTask(id,at:NSPoint(x:-14500,y:-16000))
            let dest=try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:launcher,containing:[])
            guard let sourceView=web as? CardObjectView,let destination=dest as? CardObjectView,let window=dest.window else { throw PipelineFailure.presentation }
            try await GoalProtocolCheck.waitFor { sourceView.objects.binding() != nil && destination.objects.binding() != nil }
            @MainActor func state(_ key:String) -> String? { model.work.artifact(result)?.values[key] }
            @MainActor func point(_ selector:String) async throws -> [CGFloat] {
                guard let coords=try await dest.callAsyncJavaScript("""
                  const el=document.querySelector(selector);el.scrollIntoView({block:'nearest'});
                  const r=el.getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2];
                  """,arguments:["selector":selector],in:nil,contentWorld:CardObjects.world) as? [Double], coords.count==2 else { throw PipelineFailure.execution }
                return coords.map { CGFloat($0) }
            }
            @MainActor func drop(_ url:URL,_ selector:String) async throws {
                let p=try await point(selector)
                destination.objects.previewDrop(p)
                _=try await dest.callAsyncJavaScript("return true",arguments:[:],in:nil,contentWorld:CardObjects.world)
                let target=try await dest.evaluateJavaScript("document.querySelector('[data-ferrila-drop]')?.id") as? String
                try check(target==String(selector.dropFirst()),"Only the actual port \(selector) lights before drop")
                let y=p[1]*dest.pageZoom
                let location=dest.convert(NSPoint(x:p[0]*dest.pageZoom,y:dest.isFlipped ? y : dest.bounds.height-y),to:nil)
                let dragBoard=NSPasteboard.withUniqueName()
                defer { dragBoard.releaseGlobally() }
                guard let binding=destination.objects.binding(),dragBoard.writeObjects([url as NSURL]),
                      destination.receiveDrop(dragBoard,at:location,binding:binding) else { throw PipelineFailure.presentation }
            }
            try await CardAppProbe.click(web,"tbody tr:first-child td")
            _=try await web.evaluateJavaScript("true")
            try CardAppProbe.press(web,key:"a",code:0,flags:.command)
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelectorAll('[data-ferrila-selected]').length") as? Int==3 }
            try await CardObjectCheck.render(web,"selected-rows")
            let (url,actual,text)=try await CardObjectCheck.receive(web,"tbody tr:first-child td")
            let json=try JSONSerialization.jsonObject(with:actual) as? [String:Any]
            let expected=[["P,7","3"],["R",""],["Ω","−0.1"]]
            try check(json?["rows"] as? [[String]]==expected && json?["columns"] as? [String]==["Core","Δ (mm)"] &&
                      text=="Core\tΔ (mm)\nP,7\t3\nR\t\nΩ\t−0.1",
                      "A real table gesture exposes only the selected visible values, units and gaps")
            try await drop(url,"#b")
            let csv="Core,Δ (mm)\r\n\"P,7\",3\r\nR,\r\nΩ,−0.1"
            try await GoalProtocolCheck.waitFor { state("two")==csv }
            try check(state("one")=="" && model.attachments(for:id).isEmpty,"A second typed port chooses CSV over JSON without adding a conversation file")
            try CardAppProbe.press(dest,key:"z",code:6,flags:.command)
            try await GoalProtocolCheck.waitFor { state("two")=="" }
            try CardAppProbe.press(dest,key:"z",code:6,flags:[.command,.shift])
            try await GoalProtocolCheck.waitFor { state("two")==csv }
            try check(state("two")==csv,"One undo and redo restore the persisted custom port value")
            sourceView.objects.testBoard=board
            try CardAppProbe.press(web,key:"c",code:8,flags:.command)
            try await GoalProtocolCheck.waitFor { board.string(forType:.fileURL) != nil }
            try await CardAppProbe.click(dest,"#a")
            _=try await dest.evaluateJavaScript("document.querySelector('#a').focus();true")
            try check(model.handleAttachmentPaste(from:board,to:id,in:window),"A real selected table copy reaches the focused JSON port")
            try await GoalProtocolCheck.waitFor { state("one")==String(data:actual,encoding:.utf8) }
            let previous=model.work.artifact(result)?.values
            let invalid=CardRepresentation(name:"invalid.csv",type:"text/csv",bytes:Data("invalid".utf8))
            let p=try await point("#b")
            let test=try await dest.callAsyncJavaScript("""
                const m=[{name:'invalid.csv',type:'text/csv'}], r=await cardObjects.reserve(m,true,p);
                return await cardObjects.importFiles(r.token,[{...m[0],bytes}]);
                """,arguments:["p":p,"bytes":invalid.bytes.base64EncodedString()],in:nil,contentWorld:CardObjects.world) as? Bool
            try check(test==false && model.work.artifact(result)?.values==previous,"A rejected custom transformation cannot partially overwrite the saved set")
            let (address,_,_)=try await CardObjectCheck.receive(web,"#address")
            try await drop(address,"#url")
            try await GoalProtocolCheck.waitFor { try await dest.evaluateJavaScript("document.querySelector('input').value") as? String=="https://example.invalid/transect" }
            try check(state("three")=="" && dest.url?.host != "example.invalid","A URL is inserted literally without navigation or submission")
            try await CardAppProbe.click(web,"#reading")
            _=try await web.evaluateJavaScript("document.querySelector('#reading').focus();true")
            try CardAppProbe.press(web,key:"l",code:37,flags:[.command,.option])
            do { try await GoalProtocolCheck.waitFor { model.pendingTransfer?.link != nil } }
            catch {
                let visible=try await web.callAsyncJavaScript("return [document.activeElement.id,!!cardObjects.published('reading')]",arguments:[:],in:nil,contentWorld:CardObjects.world)
                throw AppError.message("Link gesture unavailable. Focus and visible reading \(String(describing:visible)), reported \(model.attachmentIssue?.message ?? "-")")
            }
            try await GoalProtocolCheck.waitFor { try await dest.evaluateJavaScript("document.querySelector('#c').hasAttribute('data-ferrila-pick')") as? Bool==true }
            try await CardAppProbe.click(dest,"#c")
            try await GoalProtocolCheck.waitFor { state("three")=="17 μm" && model.cardLinks.count==1 }
            try await CardAppProbe.click(web,"#next")
            try await GoalProtocolCheck.waitFor { state("three")=="18 μm" }
            try await CardAppProbe.click(web,"tbody tr:nth-child(2) td")
            try await GoalProtocolCheck.waitFor { try await dest.evaluateJavaScript("document.querySelector('[data-ferrila-related]')?.dataset.record") as? String=="k8" }
            try await CardObjectCheck.render(dest,"linked-reading")
            try check(try await dest.evaluateJavaScript("document.querySelectorAll('[data-ferrila-related]').length") as? Int==1 &&
                      CardLink.read(model.preferences)==model.cardLinks && state("one")==String(data:actual,encoding:.utf8),
                      "An explicit public value follows edits. Only the matching record highlights and the copied snapshot stays independent")
            try CardAppProbe.press(web,key:"\u{1b}",code:53)
            try await GoalProtocolCheck.waitFor { try await dest.evaluateJavaScript("document.querySelectorAll('[data-ferrila-related]').length") as? Int==0 }
            _=try await web.evaluateJavaScript("document.querySelector('#reading').hidden=true;true")
            try await GoalProtocolCheck.waitFor { try await dest.evaluateJavaScript("document.querySelector('#c').dataset.ferrilaLinked") as? String=="broken" }
            try check(state("three")=="18 μm","Hiding a shared output stops the link and leaves the stored copy intact")
            guard let binding=destination.objects.binding() else { throw PipelineFailure.presentation }
            model.disconnectPort("three",in:binding)
            try await CardAppProbe.click(web,"#next")
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('#reading').value") as? String=="19 μm" }
            try check(state("three")=="18 μm" && model.cardLinks.isEmpty && source != id,"Disconnect preserves the saved value and stops following")
            let notePoint=try await point("#notes")
            let cue="WEBVTT\n\n00:00.000 --> 00:02.000\n潮汐"
            let inserted=try await dest.callAsyncJavaScript("""
                const note=document.querySelector('#notes'), file={name:'cue.vtt',type:'text/vtt'};
                const r=await cardObjects.reserve([file],true,p);
                if (r.status!=='bound' || !await cardObjects.importFiles(r.token,[{...file,bytes}])) return false;
                const invalid=await cardObjects.reserve([file],true,p);
                if (await cardObjects.importFiles(invalid.token,[{...file,bytes:'/w=='}])) return false;
                const binary=await cardObjects.reserve([{name:'raw',type:'application/octet-stream'}],true,p);
                note.dataset.accept='text/csv';note.dataset.receive='table';
                const typed=await cardObjects.reserve([{...file,alternatives:[{name:'copy.txt',type:'text/plain'}]}],true,p);
                return binary.status==='invalid' && typed.status==='invalid' && note.value===cue;
                """,arguments:["p":notePoint,"bytes":Data(cue.utf8).base64EncodedString(),"cue":cue],in:nil,contentWorld:CardObjects.world) as? Bool
            try check(inserted==true,"Text editing accepts subtitles literally and preserves the value on invalid bytes, binary data and incompatible explicit ports")
        }
    }
}
#endif
