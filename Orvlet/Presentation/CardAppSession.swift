import SwiftUI
import WebKit
import UniformTypeIdentifiers
import Combine

@MainActor
final class CardAppSession: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate, WKUIDelegate {
    private static let world = CardObjects.world
    private static let receivers = Bundle.main.url(forResource:"card-receivers",withExtension:"js")
        .flatMap { try? String(contentsOf:$0,encoding:.utf8) } ?? ""
    private static let projections = Bundle.main.url(forResource:"card-projections",withExtension:"js")
        .flatMap { try? String(contentsOf:$0,encoding:.utf8) } ?? ""
    // Only position metadata crosses a program replacement. The regular state
    // and draft bindings continue to own the field contents.
    @MainActor final class EditPosition {
        private weak var window: NSWindow?
        private let artifact: UUID
        private let values: [String:Any]
        private let hadFocus: Bool

        private init(_ web:WKWebView, artifact:UUID, values:[String:Any]) {
            self.artifact = artifact
            self.values = values
            window = web.window
            hadFocus = web.window?.isKeyWindow == true && Self.focused(web)
        }
        private static func focused(_ web:WKWebView) -> Bool {
            guard let responder = web.window?.firstResponder as? NSView else { return false }
            return responder === web || responder.isDescendant(of:web)
        }
        static func capture(_ model:AppModel, view:WorkView) async -> EditPosition? {
            guard let mount = model.projectMounts.allObjects.first(where:{ $0.id == view.id && $0.ready() && $0.view?.window != nil }),
                  let web = mount.view as? WKWebView, let window = web.window,
                  let values = try? await web.callAsyncJavaScript("""
                    const f=document.activeElement, key=f?.dataset?.field;
                    const p={x:scrollX,y:scrollY};
                    if (key && key.length<256 && f.matches('input:not([type=password]):not([type=file]),textarea')) {
                      Object.assign(p,{field:key,type:f.type,start:f.selectionStart,end:f.selectionEnd,top:f.scrollTop});
                    }
                    return p;
                    """,arguments:[:],in:nil,contentWorld:CardAppSession.world) as? [String:Any],
                  web.window === window, mount.ready() else { return nil }
            return EditPosition(web, artifact:view.selected, values:values)
        }

        func apply(to web:WKWebView, selected:UUID?) {
            guard let window, web.window === window, selected == artifact else { return }
            let focus = hadFocus && window.isKeyWindow && (window.firstResponder === window || Self.focused(web))
            web.callAsyncJavaScript("""
                if (focus && p.field && document.activeElement===document.body) {
                  const matches=Array.from(document.querySelectorAll('input[data-field],textarea[data-field]'))
                    .filter(f=>f.dataset.field===p.field && f.type===p.type && !f.disabled);
                  if (matches.length===1) {
                    const field=matches[0];
                    field.focus({preventScroll:true});
                    if (p.start!==null && p.end!==null) field.setSelectionRange(p.start,p.end);
                    field.scrollTop=p.top;
                  }
                }
                scrollTo(p.x,p.y);
                """,arguments:["p":values,"focus":focus],in:nil,in:CardAppSession.world) { _ in }
        }
    }
    private weak var web: WKWebView?
    var mount: ProjectSurface.Mount?
    private var program: CardProgram?
    private weak var projectModel: AppModel?
    private var projectActive: (() -> Bool)?
    private(set) var preview: ProjectPreview?
    #if DEBUG
    var testFrame: CGImage?
    #endif
    private(set) var capturePanel: ProjectCapture?
    var probePreview: ((String) -> Void)?

    func bindDevices(_ model: AppModel, valid: @escaping () -> Bool) {
        projectModel = model
        projectActive = valid
    }

    private var hasActiveProject: Bool {
        guard !isolated, issue == nil, let web, let window = web.window, window.isVisible, window.alphaValue > 0, !window.isMiniaturized,
              !web.isHiddenOrHasHiddenAncestor, !web.visibleRect.isEmpty, !NSApp.isHidden,
              projectActive?() == true else { return false }
        return true
    }

    // Keep a pending gesture tied to the same mounted project through an
    // asynchronous picker, system permission dialog, or local conversion.
    private struct ProjectBinding {
        let id:UUID
        let version:String
        let current:() -> Bool
    }

    private func activeBinding(in view:WKWebView) -> ProjectBinding? {
        guard let model = projectModel, let mount, let window = view.window, view === web,
              hasActiveProject, !window.ignoresMouseEvents, mount.ready(),
              let selected = model.work.view(mount.id)?.selected, let item = model.work.artifact(selected) else { return nil }
        let epoch = model.preferences.string(forKey:OperationReview.epochKey)
        let revision = item.revision
        return ProjectBinding(id:mount.id,version:"\(selected)/\(revision)") { [weak self, weak model, weak mount, weak view, weak window] in
            guard let self, let model, let mount, let view, let window else { return false }
            return self.hasActiveProject && self.web === view && view.window === window && !window.ignoresMouseEvents &&
                self.mount === mount && mount.ready() && model.work.view(mount.id)?.selected == selected &&
                model.work.artifact(selected)?.revision == revision && model.preferences.string(forKey:OperationReview.epochKey) == epoch
        }
    }

    private func handleProjectRead(_ body: [String:Any], web: WKWebView) {
        if let id = body["preview"] as? String {
            guard ready, let capability = DeviceCapability(rawValue:id), capability.previewAction != nil else { return }
            var transform: CGAffineTransform?
            if let raw = body["transform"] {
                guard let m = raw as? [CGFloat], m.count == 6, m.allSatisfy(\.isFinite) else {
                    if isolated { fail("Invalid data-preview-transform. Use a CSS 2D transform.") }
                    return
                }
                transform = CGAffineTransform(a:m[0],b:-m[1],c:-m[2],d:m[3],tx:m[4],ty:-m[5])
            }
            if isolated { probePreview?(id); return }
            guard let model = projectModel, let binding = activeBinding(in:web), let container = web.superview,
                  preview?.superview == nil, capturePanel?.superview == nil, filePanel == nil,
                  let task = model.sideTasks.first(where: { $0.id == binding.id }) else { return }
            if capability != .camera {
                let capture = ProjectCapture(model:model,device:capability,valid:binding.current)
                capturePanel = capture
                capture.present(in:container)
                return
            }
            let review = OperationReview("Device",impact:body["bound"] as? Bool == true ? .boundLocal : .sensitive,
                target:binding.id.uuidString,operation:id,version:binding.version)
            let panel = ProjectPreview(model:model,title:String(task.title.prefix(64)),transform:transform,valid:binding.current)
            preview = panel
            #if DEBUG
            panel.simulatedFrame = testFrame
            #endif
            panel.present(in:container, direct:review.policy(model.preferences) == .direct)
        } else if let number = body["read"] as? Int, let id = body["id"] as? String, id.utf8.count <= 80 {
            var result: [String:Any] = ["status":"unavailable"]
            if body["artifact"] as? Bool == true {
                if let model = projectModel, hasActiveProject, let mount, let item = model.workflowOutput(for:mount.id) {
                    let ext = (item.filename as NSString).pathExtension
                    let resource = try? BoundResource(data:item.data,mime:UTType(filenameExtension:ext)?.preferredMIMEType)
                    if let resource {
                        result = ["status":"available","name":item.filename,"sha256":resource.digest,"url":resource.dataURL]
                    }
                }
            } else if let model = projectModel, hasActiveProject,
               let value = try? DeviceCapability.execute(["operation":"read","id":id],model:model) {
                result = value
            }
            Task { [weak self, weak web] in
                guard let self, let web, self.web === web else { return }
                let value = self.hasActiveProject ? result : ["status":"unavailable"]
                _ = try? await web.callAsyncJavaScript("dispatchEvent(new CustomEvent('ferrila-reading',{detail:{number,result}}))",
                    arguments:["number":number,"result":value],in:nil,contentWorld:.page)
            }
        }
    }
    // The page can request a representation. Only the isolated observer can
    // identify the actual control and consume its current user gesture.
    private static let clipboardAPI = """
    (() => {
      const formats = new Set(\(JSONText.encode(ClipboardFormat.allCases.map(\.rawValue))));
      class Item {
        constructor(entries) { this.entries=entries; this.types=Object.keys(entries) }
        static supports(type){ return formats.has(type) }
        async getType(type) {
          if (!Object.hasOwn(this.entries,type)) throw new DOMException('Missing representation','NotFoundError');
          const data=await this.entries[type];
          return data instanceof Blob ? data : new Blob([data],{type});
        }
      }
      const write = async items => {
        if (items?.length!==1) throw new DOMException('Provide one item','NotSupportedError');
        const item=items[0], format=item.types[0];
        if (item.types.length!==1 || !formats.has(format)) throw new DOMException('Unsupported representation','NotSupportedError');
        const job=crypto.getRandomValues(new Uint32Array(4)).join('-');
        const notify=detail=>dispatchEvent(new CustomEvent('card-copy',{detail:JSON.stringify({job,...detail})}));
        return new Promise((resolve,reject)=>{
          const finish=ok=>{
            clearTimeout(timer); removeEventListener('card-copy-reply',reply);
            ok ? resolve() : reject(new DOMException('Copy failed','NotAllowedError'));
          };
          const reply=e=>{const data=JSON.parse(e.detail);if(data.job===job)finish(data.ok)};
          const timer=setTimeout(()=>finish(false),4000);
          addEventListener('card-copy-reply',reply);
          notify({start:true,format});
          Promise.resolve().then(()=>item.getType(format)).then(blob=>{
            if (!(blob instanceof Blob) || !blob.size || blob.size>\(CardProgram.storageBudget) ||
                (blob.type && blob.type.split(';')[0]!==format)) throw Error();
            const reader=new FileReader();
            reader.onload=()=>notify({base64:reader.result.split(',')[1]});
            reader.onerror=()=>notify({failed:true});
            reader.readAsDataURL(blob);
          }).catch(()=>notify({failed:true}));
        });
      };
      const read = textOnly => new Promise((resolve,reject)=>{
        const job=crypto.getRandomValues(new Uint32Array(4)).join('-');
        const timeout=setTimeout(()=>reply({detail:job}),60000);
        const reply=event=>{
          if (event.detail!==job && event.detail?.job!==job) return;
          clearTimeout(timeout);
          removeEventListener('card-paste-reply',reply);
          const {files,text}=event.detail;
          if (typeof text==='string') return resolve(textOnly ? text : [new Item({'text/plain':text})]);
          if (textOnly || !files) return reject(new DOMException('Paste unavailable','NotAllowedError'));
          resolve(files.map(file=>new Item({[file.type]:file})));
        };
        addEventListener('card-paste-reply',reply);
        dispatchEvent(new CustomEvent(textOnly?'card-paste-text':'card-paste',{detail:job}));
      });
      Object.defineProperty(window,'ClipboardItem',{value:Item});
      Object.defineProperty(navigator,'clipboard',{value:Object.freeze({
        read:()=>read(false),readText:()=>read(true),write,writeText:text=>write([new Item({'text/plain':String(text)})])
      })});
    })();
    """
    private static let clipboardObserver = """
    let copyJob;
    const copyTargets = new Map();
    window.finishCopyControl = (token, ok) => {
      const control = copyTargets.get(token);
      copyTargets.delete(token);
      if (control?.isConnected) control.dispatchEvent(new CustomEvent('copyresult',{bubbles:true,detail:ok}));
    };
    const respond=(job,ok)=>dispatchEvent(new CustomEvent('card-copy-reply',{detail:JSON.stringify({job,ok})}));
    const clipboardClick=()=>click && click.event.eventPhase!==Event.NONE && eligible(click.control) &&
      !click.control.closest('[data-download],a[download],[data-device-preview]');
    const requestPaste = event=>{
      const job=event.detail;
      if (typeof job!=='string' || !job || job.length>64) return;
      if (!clipboardClick()) return dispatchEvent(new CustomEvent('card-paste-reply',{detail:job}));
      const {control,binding}=click;
      click=null;
      const spec=bindings.get(control);
      if (!spec || spec.selector!==binding || spec.device || spec.paste!==control.dataset.paste)
        return dispatchEvent(new CustomEvent('card-paste-reply',{detail:job}));
      send({paste:job,textOnly:event.type==='card-paste-text',control:binding,
            declared:spec.paste||'',step:window.fileProbeStep||''});
    };
    addEventListener('card-paste',requestPaste,true);
    addEventListener('card-paste-text',requestPaste,true);
    addEventListener('click',e=>{ if(e.isTrusted)copyJob=null },true);
    addEventListener('card-copy',event=>{
      if(typeof event.detail!=='string')return;
      const {job,start,format,base64}=JSON.parse(event.detail);
      if(typeof job!=='string'||job.length>64)return;
      if(start){
        if(!clipboardClick()) {
          if(isolated)send({clipboardRejected:true});
          return respond(job,false);
        }
        copyJob={job,format,control:click.binding,step:window.fileProbeStep||'',expires:performance.now()+3000};
        send({clipboardStart:job});
        click=null;
      } else if(copyJob?.job===job) {
        const binding=copyJob;copyJob=null;
        if(performance.now()>binding.expires)return respond(job,false);
        send({...binding,clipboard:true,base64:base64||''});
      }
    },true);
    """

    private var pasteMenu: NSMenu?
    struct PasteBinding:Hashable {
        let control:String
        let textOnly:Bool
        let image:Bool
    }
    private(set) var sampledPastes = Set<PasteBinding>()
    private var legacyPastes:Set<PasteBinding>?
    private var legacyPickers:[String]?
    private var fileOffer: UUID?
    private var pasteJob:Task<Void,Never>?
    #if DEBUG
    var testPasteMenu: ((NSMenu) -> Bool)?
    #endif

    private var acceptsPaste: Bool {
        ready && hasActiveProject && mount?.ready() == true && web?.window?.ignoresMouseEvents == false &&
            preview?.superview == nil && capturePanel?.superview == nil && filePanel == nil
    }

    private func confirmPaste(in web: WKWebView, text: Bool) -> Bool {
        guard pasteMenu == nil, let window = web.window else { return false }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let title = text ? interfaceLanguage.text("允许粘贴文字","Allow Text Paste")
                         : interfaceLanguage.text("允许粘贴图片","Allow Image Paste")
        menu.addItem(withTitle:title,action:nil,keyEquivalent:"")
        #if DEBUG
        if privateClipboard { return testPasteMenu?(menu) == true }
        #endif
        pasteMenu = menu
        defer { pasteMenu = nil }
        return menu.popUp(positioning:nil, at:web.convert(window.mouseLocationOutsideOfEventStream,from:nil), in:web)
    }

    private func requestPaste(_ job:String, textOnly:Bool, step:String?, control:String, declared:String, web:WKWebView) {
        if isolated {
            guard ready, step == probeStep, let sample = pendingSample else { return denyPaste(job,web:web) }
            pendingSample = nil
            let image = !textOnly && AttachmentStore.Input.file(sample).mayBeImage
            guard declared.isEmpty || declared == (image ? "image" : "text") else {
                return fail("Use a sample matching the declared data-paste type.")
            }
            sampledPastes.insert(.init(control:control,textOnly:textOnly,image:image))
            if image {
                deliverPaste([.file(sample)],job:job,web:web)
            } else {
                deliverTextPaste(try? String(contentsOf:sample, encoding:.utf8),job:job,web:web)
            }
            return
        }
        guard acceptsPaste, let model = projectModel, let project = activeBinding(in:web), pasteJob == nil,
              let surface = model.sideTasks.first(where:{ $0.id == project.id })?.taskSurface,
              let program, surface.markup.program == program else {
            return denyPaste(job,web:web)
        }
        let board = copyBoard, version = board.changeCount
        let deadline = ContinuousClock.now + .seconds(60)
        let current = { [weak self] in
            !Task.isCancelled && ContinuousClock.now < deadline && self?.acceptsPaste == true &&
                project.current() && board.changeCount == version
        }
        pasteJob = Task { [weak self, weak web] in
            guard let self, let web else { return }
            defer { self.pasteJob = nil }
            // Older programs used sampleFile for both file pickers and paste.
            // Recover the actual clipboard binding, never infer it from a caption.
            if declared.isEmpty && legacyPastes == nil {
                legacyPastes = []
                if program.checks.contains(where:{ $0.sampleFile != nil }) {
                    let verified = try? await CardAppProbe.verify(surface)
                    legacyPastes = verified?.pastes
                    legacyPickers = verified?.pickers
                }
            }
            guard current() else { return denyPaste(job,web:web) }
            let types = board.types ?? []
            let image = !textOnly && types.contains { $0 == .fileURL || UTType($0.rawValue)?.conforms(to:.image) == true }
            let binding = PasteBinding(control:control,textOnly:textOnly,image:image)
            if declared.isEmpty, !image, legacyPastes?.contains(binding) != true,
               await CardAppProbe.insertsSample(surface,binding:binding) {
                legacyPastes = (legacyPastes ?? []).union([binding])
            }
            guard image || types.contains(.string) && !types.contains(.fileURL),
                  declared.isEmpty ? legacyPastes?.contains(binding) == true : declared == (image ? "image" : "text"),
                  await pasteControlIsCurrent(control,in:web), current() else { return denyPaste(job,web:web) }
            let review = OperationReview("Paste",impact:.boundLocal,target:project.id.uuidString,
                operation:control,version:"\(project.version)/\(version)/\(image)")
            let decision = review.policy(model.preferences)
            if decision == .ask {
                guard confirmPaste(in:web,text:!image), current(), await pasteControlIsCurrent(control,in:web), current()
                else { return denyPaste(job,web:web) }
            }
            if !image {
                let text = board.string(forType:.string)
                guard current() else { return denyPaste(job,web:web) }
                return deliverTextPaste(text,job:job,web:web)
            }
            guard let inputs = try? model.pasteInputs(from:board,to:project.id), !inputs.isEmpty,
                  current(), inputs.allSatisfy(\.mayBeImage) else { return denyPaste(job,web:web) }
            deliverPaste(inputs,job:job,web:web,control:control,current:current)
        }
    }

    private func pasteControlIsCurrent(_ control:String, in web:WKWebView) async -> Bool {
        (try? await web.callAsyncJavaScript("return window.currentControl(key)",arguments:["key":control],
            in:nil,contentWorld:Self.world)) as? Bool == true
    }

    private func deliverTextPaste(_ text:String?, job:String, web:WKWebView) {
        guard let text, !text.isEmpty else { return denyPaste(job,web:web) }
        web.callAsyncJavaScript("dispatchEvent(new CustomEvent('card-paste-reply',{detail:{job,text}}))",
                                arguments:["job":job,"text":text],in:nil,in:.page) { _ in }
    }

    private func denyPaste(_ job:String, web:WKWebView) {
        web.callAsyncJavaScript("dispatchEvent(new CustomEvent('card-paste-reply',{detail:job}))",
                                arguments:["job":job],in:nil,in:.page) { _ in }
    }

    // A file drag can arrive directly in WebKit or through the surrounding
    // native view. Both can request the same proof in the isolated observer.
    // Only fictional samples are used, never the user's file.
    func userContentController(_ controller:WKUserContentController, didReceive message:WKScriptMessage,
                               replyHandler:@escaping @MainActor (Any?,String?) -> Void) {
        guard message.name == "filePickers", message.frameInfo.isMainFrame, acceptsPaste,
              let web, message.webView === web, let project=activeBinding(in:web),
              let surface=projectModel?.sideTasks.first(where:{ $0.id == project.id })?.taskSurface,
              let program, surface.markup.program == program,
              program.checks.contains(where:{ $0.sampleFile != nil }) else { return replyHandler([],nil) }
        if let legacyPickers { return replyHandler(legacyPickers,nil) }
        Task { [weak self] in
            let proof = try? await CardAppProbe.verify(surface)
            guard let self, project.current(), self.acceptsPaste else { return replyHandler(nil,nil) }
            self.legacyPickers = proof?.pickers ?? []
            self.legacyPastes = proof?.pastes
            replyHandler(self.legacyPickers,nil)
        }
    }

    // Resolve the receiving control before reading file bytes. Don't guess
    // between compatible controls or route a command-bar attachment here.
    func offerFiles(_ inputs:[AttachmentStore.Input],drop:Bool,point:CGPoint? = nil,pick:Int?=nil) -> Bool {
        guard acceptsPaste, let web, let project = activeBinding(in:web), !inputs.isEmpty else { return false }
        let offer=UUID()
        fileOffer=offer
        Task { [weak self, weak web] in
            guard let self, let web, let model = self.projectModel, self.fileOffer == offer, project.current() else { return }
            let current = { [weak self] in
                self?.fileOffer == offer && self?.acceptsPaste == true && project.current()
            }
            do {
                let coordinates = point.map { [$0.x / web.pageZoom,$0.y / web.pageZoom] }
                let choices = try inputs.enumerated().map { try $0.element.variants($0.offset) }
                let metadata = try Self.metadata(inputs,choices:choices)
                let result = try await web.callAsyncJavaScript("return await cardObjects.reserve(metadata,drop,point,pick)",
                    arguments:["metadata":metadata,"drop":drop,"point":coordinates as Any? ?? NSNull(),"pick":pick as Any? ?? NSNull()],
                    in:nil,contentWorld:Self.world) as? [String:Any] ?? [:]
                guard current(), result["status"] as? String != "stale" else { return }
                if let token = result["token"] as? Int, token>0 {
                    let types=metadata.map { $0["type"] as? String ?? "application/octet-stream" }
                    let rows = try await Self.filePayload(inputs,choices:choices,types:types,indices:result["indices"] as? [Int] ?? [])
                    guard current() else { return }
                    let ok = try await web.callAsyncJavaScript("return await cardObjects.importFiles(token,rows)",
                        arguments:["token":token,"rows":rows],in:nil,contentWorld:Self.world)
                    guard current() else { return }
                    if ok as? Bool != true {
                        self.onFileError?("输入位置已改变，请重新选择。","The input changed. Choose the file again.")
                    } else if model.attachmentIssue?.target == project.id {
                        model.attachmentIssue = nil
                    }
                    return
                }
                let status = result["status"] as? String
                let direct = model.sideTasks.first(where:{ $0.id == project.id })?.usesProjectFiles == true
                // Some earlier tools implement an image paste event without a
                // file control. Only offer the dropped pixels, never the clipboard.
                if pick == nil && inputs.allSatisfy(\.mayBeImage) && ((status == "unbound" && (direct || !drop)) || (status == "hidden" && !drop)) {
                    self.deliverPaste(inputs,job:nil,web:web,toDocument:drop,current:current)
                } else if direct || pick != nil || status != "unbound" {
                    self.fileIssue(status)
                } else {
                    try model.storeAttachments(inputs,to:project.id,reversible:true)
                }
            } catch {
                if current() { model.attachmentIssue = (project.id,error.localizedDescription) }
            }
        }
        return true
    }

    static func metadata(_ inputs:[AttachmentStore.Input],choices:[[CardRepresentation]]) throws -> [[String:Any]] {
        try inputs.enumerated().map { i,input in
            if case .file(let url)=input {
                let offered=AttachmentDrag.offers[url.resolvingSymlinksInPath()]
                return CardRepresentation.offer(url.lastPathComponent,type:offered?.type)
            }
            guard let first=choices[i].first else { throw CocoaError(.fileReadCorruptFile) }
            return CardRepresentation.offer(first.name,type:first.type,alternatives:Array(choices[i].dropFirst()))
        }
    }

    @concurrent static func filePayload(_ inputs:[AttachmentStore.Input],choices:[[CardRepresentation]],types:[String],indices:[Int]) async throws -> [[String:String]] {
        var rows=[[String:String]](), remaining=AttachmentStore.maximumBytes
        for (index,input) in inputs.enumerated() {
            try Task.checkCancellation()
            let option=indices.indices.contains(index) ? indices[index] : 0
            var value:CardRepresentation
            let convert=types[index]=="image/svg+xml" && option==max(1,choices[index].count)
            if case .file(let url)=input {
                guard option==0 || convert else { throw CocoaError(.fileReadCorruptFile) }
                value=CardRepresentation(name:url.lastPathComponent,type:types[index],
                    bytes:try AttachmentStore.fileBytes(url,invalidFile:"Invalid file"))
            } else {
                let selected=convert ? 0 : option
                guard choices[index].indices.contains(selected) else { throw CocoaError(.fileReadCorruptFile) }
                value=choices[index][selected]
            }
            if convert {
                guard let image=WorkflowOutput.vectorImage(value.bytes,fitting:CGSize(width:1600,height:1600)),
                      let png=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]) else { throw CocoaError(.fileReadCorruptFile) }
                value=CardRepresentation(name:(value.name as NSString).deletingPathExtension+".png",type:"image/png",bytes:png)
            }
            remaining -= value.bytes.count
            guard remaining>=0 else { throw CocoaError(.fileReadTooLarge) }
            if value.type.hasPrefix("image/"),AttachmentStore.imageType(value.bytes,extension:(value.name as NSString).pathExtension.lowercased())==nil {
                throw CocoaError(.fileReadCorruptFile)
            }
            var row=value.metadata
            row["bytes"]=value.bytes.base64EncodedString()
            rows.append(row)
        }
        return rows
    }

    func fileIssue(_ status:String?) {
        if status == "ambiguous" {
            onFileError?("请将文件拖到对应的输入区。","Drop the file on the intended input.")
        } else {
            onFileError?("这里无法接收这个文件。请检查格式或选择输入区。","Check the file type or select an input first.")
        }
    }

    // A declined paste belongs to the user. Only an explicit tray stores it.
    private func deliverPaste(_ inputs:[AttachmentStore.Input], job:String?, web:WKWebView,
                              control:String? = nil, toDocument:Bool = false, current:@escaping () -> Bool = { true }) {
        Task { [weak self, weak web, weak window = web.window] in
            let images = try? await WorkflowMedia.pasteImages(inputs)
            guard let self, let web, let window, self.web === web, web.window === window,
                  self.isolated || self.acceptsPaste && current() else {
                if let job, let web { self?.denyPaste(job,web:web) }
                return
            }
            if let images {
                if let control, let job {
                    guard await self.pasteControlIsCurrent(control,in:web), current() else { return self.denyPaste(job,web:web) }
                }
                do {
                    let handled = try await web.callAsyncJavaScript("""
                        const files=images.map((data,i)=>{
                          const raw=atob(data), bytes=new Uint8Array(raw.length);
                          for (let j=0;j<raw.length;j++) bytes[j]=raw.charCodeAt(j);
                          return new File([bytes],'Image-'+(i+1)+'.png',{type:'image/png'});
                        });
                        if (job) {
                          dispatchEvent(new CustomEvent('card-paste-reply',{detail:{job,files}}));
                          return true;
                        }
                        const data=new DataTransfer();
                        for (const file of files) data.items.add(file);
                        const event=new ClipboardEvent('paste',{bubbles:true,cancelable:true,composed:true,clipboardData:data});
                        return !(toDocument ? document.body : document.activeElement||document.body).dispatchEvent(event);
                        """,arguments:["images":images,"job":job ?? "","toDocument":toDocument],in:nil,contentWorld:.page)
                    if handled as? Bool == true {
                        if job == nil, let model = self.projectModel, let id = self.mount?.id, model.attachmentIssue?.target == id {
                            model.attachmentIssue = nil
                        }
                        return
                    }
                } catch {
                    if let job { self.denyPaste(job,web:web) }
                    self.onFileError?("未能确认图片已粘贴，请检查卡片。","Couldn’t confirm the paste. Check the card.")
                    return
                }
            }
            if let job { return self.denyPaste(job,web:web) }
            guard self.acceptsPaste, let model = self.projectModel, let id = self.mount?.id else { return }
            if model.sideTasks.first(where:{ $0.id == id })?.usesProjectFiles == true { return self.fileIssue(nil) }
            do { try model.storeAttachments(inputs,to:id) }
            catch { model.attachmentIssue = (id,error.localizedDescription) }
        }
    }

    private func handleCopy(_ body:[String:Any], web:WKWebView) {
        let job = body["job"] as? String
        var success = false
        defer {
            if let job {
                web.callAsyncJavaScript("dispatchEvent(new CustomEvent('card-copy-reply',{detail:JSON.stringify({job,ok})}))",
                    arguments:["job":job,"ok":success],in:nil,in:Self.world) { _ in }
            } else if let token = body["copyToken"] as? String {
                web.callAsyncJavaScript("window.finishCopyControl(token,ok)",
                    arguments:["token":token,"ok":success],in:nil,in:Self.world) { _ in }
            }
        }
        guard ready, isolated || (mount?.ready() == true && projectActive?() == true),
              !isolated || body["step"] as? String == probeStep,
              let control = body["control"] as? String else { return }
        do {
            guard let name = body["format"] as? String, let format = ClipboardFormat(rawValue:name) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let data:Data
            if let encoded = body["base64"] as? String {
                guard encoded.utf8.count <= 2 * CardProgram.storageBudget, let decoded = Data(base64Encoded:encoded)
                else { throw CocoaError(.fileReadCorruptFile) }
                data = decoded
            } else if let content = body["content"] as? String {
                data = try format.decode(content)
            } else { throw CocoaError(.fileReadCorruptFile) }
            guard !data.isEmpty, data.count <= CardProgram.storageBudget else { throw CocoaError(.fileReadTooLarge) }
            let board = copyBoard
            var version: Int?
            if let job {
                guard let start = pendingCopy, start.job == job else { return }
                pendingCopy = nil
                version = start.version
            }
            clipboardReceipt = try ClipboardReceipt.write(data,as:format,to:board,ifUnchangedSince:version)
            copyControl = control
            success = true
        } catch {
            if isolated { fail("The copy operation did not produce valid bytes in the requested clipboard format.",kind:.clipboard) }
            else if job == nil { onFileError?("无法复制，请检查格式和大小。","Couldn’t copy this result. Check its format and size.") }
        }
    }

    private var initialNavigation = true
    private(set) var state = [String:String]()
    private(set) var ready = false
    private(set) var issue: String?
    var isolated = false
    var schedulingActive = false
    let activity = ProjectActivity()
    var onActivity: ((ProjectActivity.Phase) -> Void)?
    var onDispose: (() -> Void)?
    var probeSignals = Set<ProjectSignal>()
    var pulseCount = 0
    var observedAudio = false
    var didRun = false, didStop = false, waitedForSignals = false
    var observeInputRead: String?
    var privateClipboard = false
    #if DEBUG
    var testClipboard: NSPasteboard?
    #endif
    private var ownedClipboard: NSPasteboard?
    private var pendingCopy: (job:String, version:Int)?
    private var copyBoard: NSPasteboard {
        #if DEBUG
        if let testClipboard { return testClipboard }
        #endif
        guard isolated || privateClipboard else { return .general }
        if let ownedClipboard { return ownedClipboard }
        let board = NSPasteboard.withUniqueName()
        ownedClipboard = board
        return board
    }
    var readOnly = Set<String>()
    private(set) var explicitActions = Set<String>()
    private(set) var clipboardReceipt:ClipboardReceipt?
    private(set) var copyControl:String?
    var copied:String? {
        guard let receipt = clipboardReceipt, receipt.format == .text else { return nil }
        return String(data:receipt.bytes,encoding:.utf8)
    }
    enum ExportResult: Equatable {
        case generated(WorkflowOutput), cancelled, saved, failed
    }
    private(set) var exportResult: ExportResult?
    private(set) var exportControl: String?
    private var exportID: Int?
    private var exportJob: String?
    var exported: WorkflowOutput? {
        if case .generated(let output) = exportResult { return output }
        return nil
    }
    private var probeFiles = [URL]()
    private(set) var pendingSample: URL?
    func prepareSample(name:String, value:String) throws {
        guard isolated else { throw PipelineFailure.execution }
        let bytes:Data
        if value.hasPrefix("data:") {
            guard let comma = value.firstIndex(of:","), value[..<comma].lowercased().hasSuffix(";base64"),
                  let data = Data(base64Encoded:Data(value[value.index(after:comma)...].utf8.filter {
                      ![9, 10, 12, 13, 32].contains($0)
                  })) else {
                throw ToolArgumentError(path:"$.app.checks",issue:"Supply plain text or a valid base64 data URL.",
                                        checkFailure:.interaction,reasonCode:"sample_encoding")
            }
            bytes = data
        } else { bytes = Data(value.utf8) }
        let file = try AttachmentDrag.stage(name:name) { try bytes.write(to:$0) }
        probeFiles.append(file)
        pendingSample = file
    }

    private(set) var probeStep = ""
    // Record accepted keys, never the private values. Even a write that is
    // immediately reverted invalidates a claim that the state stayed intact.
    private(set) var probeSavedKeys = Set<String>()
    private(set) var probeStateChanged = false
    func beginProbeStep() {
        finishExportJob("AbortError")
        pendingCopy = nil
        clipboardReceipt = nil
        copyControl = nil
        probeStep = UUID().uuidString
        probeSavedKeys.removeAll(keepingCapacity:true)
        probeStateChanged = false
        exportResult = nil
        exportControl = nil
        exportID = nil
    }
    var onFileError: ((String,String) -> Void)?
    private var filePanel: NSSavePanel?
    var interfaceLanguage = CommandBarLanguage.automatic
    static let exportLimit = 32 * 1024 * 1024
    #if DEBUG
    var testSelection: [URL]?
    var chooseTestFiles: (() -> [URL]?)?
    #endif
    var persist: (([String:String]) -> Bool)?
    var action: ((String,[String:String]) -> Void)?
    var onError: ((String) -> Void)?
    var onReady: (() -> Void)?
    var onLayout: ((Double, Double, Bool) -> Void)?
    var interaction: ((Bool) -> Void)?
    var accent = "#867bb4"
    var reduceMotion = false {
        didSet {
            guard oldValue != reduceMotion, program != nil else { return }
            web?.evaluateJavaScript("document.documentElement.dataset.reduceMotion='\(reduceMotion)'",
                                    completionHandler: nil)
        }
    }
    var stop: (() -> Void)?
    var turns: [CardTurn] = []
    var drafts = [String:String]()
    var fieldChanged: ((String,String) -> Void)?
    private var subscription: AnyCancellable?
    private var operation: AnyCancellable?
    private var pendingUpdates = [[String:Any]]()
    // The body is viewport-sized. Use the bounds of its normal-flow children
    // so a short document can shrink, even after a much taller one. Inner
    // scrollers and animated transforms do not contribute to the flow.
    static let measureContent = """
    () => {
      const body=document.body, root=document.documentElement;
      if (!body || !body.firstChild || innerWidth<1 || innerHeight<1) return null;
      const style=getComputedStyle(body);
      const flowHeight=\(CalmVisualStyle.flowHeight);
      let bottom=0,right=0;
      for (const child of body.childNodes) {
        if (child.nodeType===3 && child.textContent.trim()) {
          const range=document.createRange(); range.selectNode(child);
          bottom=Math.max(bottom,range.getBoundingClientRect().bottom+scrollY);
        } else if (child.nodeType===1) {
          const css=getComputedStyle(child);
          if (css.display==='none'||css.position==='fixed'||css.position==='absolute') continue;
          if (child.offsetHeight>0) {
            const origin=child.offsetParent===body ? body.getBoundingClientRect().top+scrollY : 0;
            bottom=Math.max(bottom,origin+child.offsetTop+flowHeight(child,css)+(parseFloat(css.marginBottom)||0));
            right=Math.max(right,child.offsetLeft+child.offsetWidth+(parseFloat(css.marginRight)||0));
          } else if (child.getClientRects().length) {
            bottom=Math.max(bottom,child.getBoundingClientRect().bottom+scrollY);
          }
        }
      }
      const scroll=Math.max(root.scrollHeight,body.scrollHeight);
      const overflow=Math.max(root.scrollWidth,body.scrollWidth);
      const height=Math.ceil(Math.max(bottom ? bottom+(parseFloat(style.paddingBottom)||0) : 0,
          scroll>innerHeight+2 ? scroll : 0));
      const width=Math.max(overflow,Math.ceil(right+(parseFloat(style.paddingRight)||0)));
      if (!height) return null;
      // A full-bleed graphic can sit outside the flow while a small caption
      // is the only measurable child. Its caption is not its intrinsic size.
      let viewport=false;
      if (height<innerHeight) {
        for (const el of body.querySelectorAll('canvas,svg,video,body > *')) {
          const box=el.getBoundingClientRect();
          if (box.width<innerWidth*.75 || box.height<innerHeight*.75) continue;
          const pos=getComputedStyle(el).position;
          if (el.matches('canvas,svg,video') || pos==='absolute' || pos==='fixed') {viewport=true;break}
        }
      }
      return {height,requiredWidth:overflow>innerWidth+2 ? width : 0,viewport};
    }
    """

    private(set) var hasStopControl = false

    func makeView(explicitActions: Set<String> = [], observeStop: Bool = false) -> WKWebView {
        self.explicitActions = explicitActions
        let config = WKWebViewConfiguration()
        CardVisibility.install(config,world:Self.world)
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        if isolated { config.preferences.inactiveSchedulingPolicy = .none }
        config.userContentController.add(self, contentWorld:Self.world, name:"app")
        if !isolated {
            config.userContentController.addScriptMessageHandler(self,contentWorld:Self.world,name:"filePickers")
        }
        let observer = """
        (() => {
          const send = message => window.webkit.messageHandlers.app.postMessage(message);
          const isolated = \(isolated ? "true" : "false");
          const explicitActions = new Set(\(JSONText.encode(Array(explicitActions))));
          if (\(observeStop)) {
            let previous = false;
            const reportStop = () => {
              const visible = Array.from(document.querySelectorAll('[data-stop]')).some(el =>
                !el.closest(':disabled,[aria-disabled=true],[inert]') && cardVisible(el));
              if (previous !== visible) { previous = visible; send({stopVisible:visible}); }
            };
            new MutationObserver(reportStop).observe(document.body, {subtree:true,childList:true,
              attributeFilter:['data-stop','hidden','disabled','aria-disabled','inert','class','style']});
            addEventListener('resize', reportStop);
            reportStop();
          }
          const updatePicker=input=>{
            if (input.files?.length && input.multiple) input.dataset.ferrilaPicked=input.files.length;
            else delete input.dataset.ferrilaPicked;
            if (input.files?.length && !input.multiple) input.dataset.ferrilaFilename=input.files[0].name;
            else delete input.dataset.ferrilaFilename;
          };
          addEventListener('change',event=>{
            if (event.target.matches?.('input[type=file]')) setTimeout(()=>updatePicker(event.target),0);
          },true);
          addEventListener('reset',event=>{
            if (event.target instanceof HTMLFormElement)
              setTimeout(()=>Array.from(event.target.elements).filter(el=>el.type==='file').forEach(updatePicker),0);
          },true);
          for (const name of ['copy','cut']) addEventListener(name,e=>{
            if (!e.isTrusted || isolated) e.preventDefault();
          },true);
          addEventListener('input', event => {
            const input = event.target;
            if ((!event.isTrusted && !window.cardObjects?.authored(event)) || !input.matches?.('textarea[data-field],input[data-field]') ||
                ['file','password','radio','checkbox','hidden'].includes(input.type)) return;
            send({field:input.dataset.field, value:input.value});
          }, true);
          let operation = 0, click, pending;
          window.cardSelector = el => {
            const path = [];
            while (el !== document.body && el) {
              if (el.id && document.querySelectorAll('#'+CSS.escape(el.id)).length === 1) {
                path.unshift('#'+CSS.escape(el.id)); break;
              }
              path.unshift(el.localName+':nth-child('+(Array.prototype.indexOf.call(el.parentElement.children,el)+1)+')');
              el = el.parentElement;
            }
            if (el === document.body) path.unshift('body');
            return path.join('>');
          };
          // Keep surviving duplicates distinct even if reordered. A redraw can reuse vacant slots.
          const slots = new WeakMap();
          function bindingsFor(selector) {
            const bindings = new Map(), groups = new Map();
            for (const el of document.querySelectorAll(selector)) {
              const key = JSON.stringify([el.localName,el.id,el.getAttribute('data-download'),el.getAttribute('download'),el.getAttribute('data-copy-type')]);
              if (!groups.has(key)) groups.set(key,{used:new Set(), fresh:[]});
              const group = groups.get(key), previous = slots.get(el);
              if (previous?.key === key && !group.used.has(previous.index)) {
                group.used.add(previous.index);
                bindings.set(el,key+':'+previous.index);
              } else group.fresh.push(el);
            }
            for (const [key,group] of groups) {
              let index = 0;
              for (const el of group.fresh) {
                while (group.used.has(index)) index++;
                slots.set(el,{key,index});
                bindings.set(el,key+':'+index++);
              }
            }
            return bindings;
          };
          window.downloadBindings = () => bindingsFor('[data-download],a[download]');
          window.copyBindings = () => bindingsFor('[data-copy]');
          const bindings = new WeakMap();
          window.installControls = fragment => {
            document.body.innerHTML=fragment;
            for(const el of document.querySelectorAll('button,[role=button],input[type=button]'))
              bindings.set(el,{selector:window.cardSelector(el),paste:el.dataset.paste,device:el.dataset.devicePreview});
          };
          window.registerLegacyControls = () => {
            for(const el of document.querySelectorAll('button,[role=button],input[type=button]'))
              if (!bindings.has(el) && !el.hasAttribute('data-paste') && !el.hasAttribute('data-device-preview'))
                bindings.set(el,{selector:window.cardSelector(el)});
          };
          window.currentControl = key => {
            const el=document.querySelector(key), spec=bindings.get(el);
            return !!(spec && spec.selector===key && eligible(el) && el.dataset.paste===spec.paste &&
              !el.closest('[data-download],[data-copy],[data-action],[data-device-preview],[data-stop]'));
          };
          \(Self.clipboardObserver)
          function claim(name,job='') {
            const active = click;
            if (!active || active.event.eventPhase === Event.NONE) return;
            click = null;
            const binding = {name, operation:++operation, control:active.binding,
                             step:window.fileProbeStep || ''};
            send({...binding,fileStart:true,job});
            return binding;
          }
          addEventListener('click', event => {
            const a = event.target.closest?.('a[download]');
            if (event.isTrusted) {
              const control = event.target.closest?.('[data-download],a[download],button,[role=button],input[type=button]');
              click = eligible(control) && !control.closest('[data-action],[data-copy],[data-stop]')
                ? {event,control,binding:control.matches('[data-download],a[download]')
                    ? window.downloadBindings().get(control) : window.cardSelector(control)} : null;
            }
            if (!a) return;
            event.preventDefault();
            download(claim(a.download),a.href);
          },true);
          addEventListener('orvlet-download', event => {
            if (typeof event.detail !== 'string') return;
            const {name,url,job,start} = JSON.parse(event.detail);
            if (!job) return download(claim(name),url);
            if (start) {
              const binding = click?.control.matches('[data-download]') && claim(name,job);
              if (binding) pending = {job,binding};
              else dispatchEvent(new CustomEvent('orvlet-receipt',{detail:JSON.stringify({job,status:'NotAllowedError'})}));
            } else if (pending?.job === job) {
              const {binding} = pending;
              pending = null;
              download(binding,url);
            }
          },true);
          async function download(binding,url) {
            if (!binding) return;
            try {
              if (typeof url !== 'string' || !/^(blob|data):/i.test(url)) throw Error();
              const blob = await (await fetch(url)).blob();
              if (!blob.size || blob.size > \(Self.exportLimit)) throw Error();
              const reader = new FileReader();
              reader.onerror = () => send({...binding,downloadFailed:true});
              reader.onload = () => send({...binding,filename:binding.name,
                                          base64:reader.result.split(',')[1]});
              reader.readAsDataURL(blob);
            } catch { send({...binding,downloadFailed:true}); }
          }
          let keyEvent;
          addEventListener('keydown', event => {
            if (!event.isTrusted) return;
            keyEvent = !event.repeat && !event.isComposing && event.keyCode !== 229 &&
              event.target === document.activeElement ? event : null;
          }, true);
          const eligible = el => el && !el.closest(':disabled,[aria-disabled=true],[inert],[hidden]') &&
            cardVisible(el) && el.getClientRects().length;
          function forwarded(control) {
            const key = keyEvent;
            if (!key || key.eventPhase === Event.NONE || !key.defaultPrevented ||
                key.target !== document.activeElement || !eligible(key.target) || !eligible(control)) return false;
            if (key.key === 'Enter' && !key.shiftKey && !key.altKey && !key.ctrlKey && !key.metaKey &&
                key.target.matches('input[data-field],textarea[data-field]')) return true;
            const shortcut = [key.ctrlKey && 'Control',key.altKey && 'Alt',key.shiftKey && 'Shift',
              key.metaKey && 'Meta',key.key].filter(Boolean).join('+').toLowerCase();
            return (key.ctrlKey || key.metaKey || /^F[0-9]+$/.test(key.key)) &&
              control.getAttribute('aria-keyshortcuts')?.toLowerCase().split(/\\s+/).includes(shortcut);
          }
          \(CardFieldScript.read)
          addEventListener('click', event => {
            const button = event.target.closest?.('[data-stop],[data-action],[data-copy]');
            if (!button || button.closest(':disabled,[aria-disabled=true],[inert]')) return;
            const explicit = explicitActions.has(button.dataset.action);
            if (explicit && !button.matches('button,[role=button],input[type=button],input[type=submit]')) return;
            if (!event.isTrusted && !forwarded(button)) return;
            keyEvent = null;
            if (button.hasAttribute('data-stop')) { send({stop:true}); return; }
            if (button.hasAttribute('data-action')) {
              const submit = explicit || button.type === 'submit';
              const validate = submit && !button.hasAttribute('formnovalidate') && !button.form?.noValidate;
              const fields = readFields(validate,button.form);
              if (fields) send({action:button.dataset.action,fields});
              return;
            }
            const el = event.target.closest?.('[data-copy]');
            if (!el || el.matches(':disabled')) return;
            const text = el.getAttribute('data-copy');
            if (!eligible(el)) return;
            const format = el.dataset.copyType ?? 'text/plain';
            const control = window.copyBindings().get(el);
            const copyToken = crypto.getRandomValues(new Uint32Array(4)).join('-');
            copyTargets.set(copyToken,el);
            send({clipboard:true,copyToken,control,format,content:text,step:window.fileProbeStep || ''});
          }, true);
          addEventListener('keydown', event => {
            if (event !== keyEvent || event.defaultPrevented || event.shiftKey || event.ctrlKey || event.altKey || event.metaKey) return;
            const field = event.target;
            const id = field.dataset.enter;
            if (!id || event.key !== 'Enter' || !field.matches('input[data-field],textarea[data-field]')) return;
            const control = [...document.querySelectorAll('[data-action]')].find(el => el.dataset.action === id && eligible(el));
            if (!control) return;
            event.preventDefault();
            control.click();
          });
          window.previewTransform = control => {
            const css = control.dataset.previewTransform;
            if (!css) return undefined;
            try {
              const m = new DOMMatrix(css);
              const values = [m.a,m.b,m.c,m.d,m.e,m.f];
              if (m.is2D && values.every(Number.isFinite)) return values;
            } catch {}
            return null;
          };
          addEventListener('click', event => {
            const control = event.target.closest?.('button[data-device-preview]');
            if (!event.isTrusted || !eligible(control)) return;
            click=null;
            const transform = window.previewTransform(control);
            const binding=bindings.get(control);
            const message = {preview:control.dataset.devicePreview,
              bound:!!binding && binding.device===control.dataset.devicePreview && !binding.paste &&
                binding.selector===window.cardSelector(control) && !control.closest('[data-action],[data-stop],[data-copy],[data-download]')};
            if (transform !== undefined) message.transform = transform;
            send(message);
          },true);
          addEventListener('ferrila-preview', () => {
            if (click && click.event.eventPhase !== Event.NONE && eligible(click.control) &&
                !click.control.closest('[data-paste],[data-download],a[download]')) {
              click=null;
              send({preview:'camera'});
            }
          },true);
          addEventListener('ferrila-read', e => {
            if (typeof e.detail !== 'string' || e.detail.length > 180) return;
            const {number,id,artifact} = JSON.parse(e.detail);
            if (Number.isSafeInteger(number) && typeof id === 'string') send({read:number,id,artifact:artifact===true});
          },true);
          let lastSignal=0, lastPhase='';
          addEventListener('ferrila-activity', e => {
            if(typeof e.detail !== 'string' || e.detail.length>512)return;
            const data=JSON.parse(e.detail),now=performance.now();
            if(!isolated && data.phase===lastPhase && now-lastSignal<32)return;
            lastSignal=now;lastPhase=data.phase;send({activity:data});
          },true);
          addEventListener('orvlet-save', e => {
            if (typeof e.detail !== 'string') return;
            const {job,patch} = JSON.parse(e.detail);
            if (typeof job !== 'string' || job.length > 64 || typeof patch !== 'string') return;
            send({saveJob:job,patch:patch.length <= \(CardProgram.storageBudget * 6) ? patch : '',
                  gesture:isolated ? window.activeSaveProbe || '' : ''});
          },true);
          addEventListener('orvlet-error', () => send({error:true}), true);
          addEventListener('focusin',()=>send({focus:true}),true);
          addEventListener('focusout',()=>send({focus:false}),true);
          const measure = \(Self.measureContent);
          let previous;
          const reportSize = () => {
            const size=measure();
            if (!size) return;
            const last=previous;
            previous={...size,w:innerWidth,h:innerHeight};
            if (last && last.w===innerWidth && last.requiredWidth===size.requiredWidth && last.viewport===size.viewport) {
              if (last.h===innerHeight && size.height===last.height) return;
              // A viewport-relative design can grow by precisely the amount
              // the host just added. Do not feed that delta back into it.
              if (last.h!==innerHeight && Math.abs((size.height-last.height)-(innerHeight-last.h))<2) return;
            }
            send(size);
          };
          (\(CalmVisualStyle.observeLayout))(document.body,reportSize);
        })();
        """
        config.userContentController.addUserScript(WKUserScript(source:observer,injectionTime:.atDocumentEnd,
            forMainFrameOnly:true,in:Self.world))
        config.userContentController.addUserScript(WKUserScript(source:Self.clipboardAPI,injectionTime:.atDocumentStart,
            forMainFrameOnly:true,in:.page))
        let view = CardObjectView(frame:.zero,configuration:config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.setValue(false,forKey:"drawsBackground")
        web = view
        return view
    }

    func load(_ markup: CardMarkup, state: [String:String]) {
        guard program == nil, let app = markup.program else { return }
        program = app
        self.state = state
        web?.loadHTMLString("""
        <!doctype html><html lang="\(interfaceLanguage.text("zh","en"))" data-reduce-motion="\(reduceMotion)"><head>
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data: blob:; connect-src data: blob:; base-uri 'none'; form-action 'none'; frame-src 'none'; object-src 'none'; worker-src 'none'">
        <style>
        @layer orvlet {
        html,body{height:100%}
        :root{color-scheme:light dark;--accent:var(--orvlet-accent,#867bb4);--ink:light-dark(#302e3e,#f1eff6);--paper:light-dark(#faf9fc,#24222b);--space:8px;--radius:10px;--muted:color-mix(in srgb,currentColor 65%, transparent);--soft:color-mix(in srgb,var(--accent) 12%,transparent);--line:color-mix(in srgb,currentColor 12%,transparent)}
        *{box-sizing:border-box}body{margin:0;padding:12px 14px;font:13px -apple-system;color:var(--ink);overflow-wrap:anywhere}
        button,input,textarea,select{font:inherit;color:inherit;accent-color:var(--accent);max-width:100%}
        \(CalmVisualStyle.controlCSS)
        \(CalmVisualStyle.programCSS)
        \(CardSymbols.css(for: app.html))
        :focus-visible{outline:2px solid var(--accent);outline-offset:2px}
        }
        </style></head><body></body></html>
        """,baseURL:nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let program, webView === web else { return }
        let prologue = """
        'use strict';
        let serial = 0;
        const readProject = (id,artifact=false) => {
          if (typeof id !== 'string' || id.length > 80) throw TypeError('Invalid capability id');
          const number = ++serial;
          return new Promise(resolve => {
            const finish = result => {
              clearTimeout(timeout);
              removeEventListener('ferrila-reading',reply);
              resolve(result);
            };
            const timeout = setTimeout(()=>finish({status:'unavailable'}),3000);
            const reply = event => {
              if (event.detail?.number === number) finish(event.detail.result);
            };
            addEventListener('ferrila-reading',reply);
            dispatchEvent(new CustomEvent('ferrila-read',{detail:JSON.stringify({number,id,artifact})}));
          });
        };
        const device = Object.freeze({read:id=>readProject(id)});
        const artifact = Object.freeze({read:()=>readProject("",true)});
        // Older cards can request video during a real click. Offer a native
        // preview without handing JavaScript a capturable MediaStream.
        const media = navigator.mediaDevices || {};
        const previewOnly = new DOMException('Use the native preview control. Raw media is unavailable.', 'NotSupportedError');
        try {
          Object.defineProperty(media,'getUserMedia',{value:constraints => {
            if (constraints?.video && !constraints.audio) dispatchEvent(new Event('ferrila-preview'));
            return Promise.reject(previewOnly);
          }});
          if (!navigator.mediaDevices) Object.defineProperty(navigator,'mediaDevices',{value:media});
        } catch {}
        \(Self.activityBridge)
        const report = event => {
          if (event?.reason !== previewOnly) window.dispatchEvent(new Event('orvlet-error'));
        };
        window.addEventListener('error',report);
        window.addEventListener('unhandledrejection',report);
        document.documentElement.style.setProperty('--orvlet-accent',accent);
        document.documentElement.dataset.reduceMotion=String(reduceMotion);
        const sheet = document.createElement('style');
        sheet.textContent = styles;
        document.head.append(sheet);
        \(CardSymbols.titles)
        // Existing cards can draw optimistically. A late rejection must not undo a newer edit.
        const confirmed = Object.assign(Object.create(null),state), pending = new Map();
        const receipt = values => {
          const job = crypto.getRandomValues(new Uint32Array(4)).join('-');
          const promise = new Promise((resolve,reject)=>pending.set(job,{values,resolve,reject}));
          promise.catch(()=>{}); // Older scripts deliberately ignore the return value.
          return {job,promise};
        };
        const refresh = changes => {
          for (const key of Object.keys(changes)) {
            if (!Object.hasOwn(state,key) || key===watchKey) continue;
            let value=confirmed[key];
            for (const {values} of pending.values()) {
              if (values && Object.hasOwn(values,key)) value=values[key];
            }
            state[key]=value;
          }
        };
        addEventListener('orvlet-receipt',event=>{
          const {job,status}=JSON.parse(event.detail);
          const request=pending.get(job);
          if (!request) return;
          pending.delete(job);
          if (request.values) {
            if (status==='saved') Object.assign(confirmed,request.values);
            refresh(request.values);
          }
          if (status==='saved' || status==='generated') request.resolve(status);
          else request.reject(new DOMException('Operation did not complete',status));
        });
        const fileEvent = detail => window.dispatchEvent(new CustomEvent('orvlet-download',{detail:JSON.stringify(detail)}));
        const exportFile = (name,content) => {
          const {job,promise}=receipt();
          fileEvent({start:true,name,job});
          Promise.resolve(content).then(blob=>{
            const url=blob instanceof Blob ? URL.createObjectURL(blob) : null;
            try { fileEvent({job,url:url || blob}); }
            finally { if (url) URL.revokeObjectURL(url); }
          }).catch(()=>fileEvent({job}));
          return promise;
        };
        // Hand off the click immediately. The same host checks the bytes, reports
        // generation and write failures, and handles cancellation without a banner.
        const bindDownload = (button,name,read) => {
          if (!button?.matches?.('button[data-download]') || typeof read !== 'function')
            throw TypeError('Use a data-download button and a content function');
          button.addEventListener('click', event => {
            event.preventDefault();
            if (!event.isTrusted) return;
            const content = Promise.resolve().then(read).then(value => {
              if (typeof value === 'string') return new Blob([value]);
              if (value instanceof Blob) return value;
              throw TypeError('Return text or a Blob');
            });
            exportFile(name,content).catch(()=>{});
          });
        };
        // Detached download links do not bubble clicks to the document.
        const clickAnchor = HTMLAnchorElement.prototype.click;
        HTMLAnchorElement.prototype.click = function() {
          if (this.isConnected || !this.hasAttribute('download')) return clickAnchor.call(this);
          fileEvent({name:this.download,url:this.href});
        };
        \(CardFieldScript.restore)
        restoreFields(state, null, drafts);
        const save = patch => {
          const values = Object.create(null);
          for (const [k,v] of Object.entries(patch)) {
            if (!Object.hasOwn(state,k) || protectedKeys.includes(k)) throw Error('Unavailable state key');
            values[k] = typeof v === 'string' ? v : JSON.stringify(v);
            if (typeof values[k] !== 'string') throw TypeError('Use a serializable value');
          }
          const {job,promise}=receipt(values);
          Object.assign(state,values);
          window.dispatchEvent(new CustomEvent('orvlet-save',{detail:JSON.stringify({job,patch:JSON.stringify(values)})}));
          return promise;
        };
        // Reuse save's ordered, optimistic state. A rejection refreshes that
        // state before the catch runs, including any newer edits still pending.
        const bindState = draw => {
          draw(state);
          return patch => {
            const written = save(patch);
            written.catch(() => draw(state));
            draw(state);
            return written;
          };
        };
        const turns = initialTurns;
        const handlers = new Set();
        const onUpdate = callback => { handlers.add(callback); return () => handlers.delete(callback); };
        window.addEventListener('orvlet-update', ({detail}) => {
          Object.assign(confirmed,detail.changes);
          refresh(detail.changes);
          if (detail.turns) turns.splice(0,turns.length,...detail.turns);
          for (const handler of handlers) handler(detail);
        });
        if (watchKey) {
          let read = false;
          const original = state[watchKey];
          Object.defineProperty(window,'__boundInputRead',{get(){return read}});
          Object.defineProperty(state,watchKey,{enumerable:true,configurable:false,
            get(){read=true;return original}});
        }
        \(Self.projections)
        \(Self.receivers)
        await (async () => {
        """
        let source = """
        \(prologue)
        \(program.script)
        })();
        return handlers.size > 0;
        """
        Task { [weak self, weak webView] in
            guard let self, let webView, self.web === webView else { return }
            if let locks = program.dependencies, !locks.isEmpty {
                do {
                    try await ProgramDependency.restore(locks)
                    for script in try ProgramDependency.scripts(locks) {
                        guard self.web === webView else { return }
                        _ = try await webView.evaluateJavaScript(script + "\n;void 0")
                    }
                } catch {
                    guard self.web === webView else { return }
                    return self.fail("A project library could not be loaded. Check its locked version and browser compatibility.", kind:.library)
                }
            }
            guard self.web === webView else { return }
            do {
                _ = try await webView.callAsyncJavaScript("window.installControls(fragment)",arguments:["fragment":program.html],in:nil,contentWorld:Self.world)
                let listens = try await webView.callAsyncJavaScript(source,arguments:["probing":self.isolated,"reduceMotion":self.reduceMotion,"resources":(program.resources ?? [:]).mapValues(\.dataURL),"styles":program.css ?? "",
                    "state":self.state,"watchKey":self.observeInputRead ?? "","protectedKeys":Array(self.readOnly),"drafts":self.drafts,"accent":self.accent,"initialTurns":self.turns.map { ["input":$0.input,"output":$0.output] }],in:nil,contentWorld:.page)
                guard self.web === webView else { return }
                if program.live == true && (listens as? Bool) != true {
                    return self.fail("Register onUpdate in a live app to render changes without reloading.")
                }
                _ = try await webView.callAsyncJavaScript("window.registerLegacyControls(); window.cardObjects?.refresh()",arguments:[:],in:nil,contentWorld:Self.world)
                guard self.web === webView else { return }
                self.ready = true
                for update in self.pendingUpdates { self.dispatch(update) }
                self.pendingUpdates.removeAll()
                self.onReady?()
            } catch {
                let line = (error as NSError).userInfo["WKJavaScriptExceptionLineNumber"] as? Int
                let offset = prologue.utf8.filter { $0 == 10 }.count + 1
                let imports = program.dependencies?.contains(where:{ $0.package != nil }) == true
                let hint = imports ? "Load named packages with require(name) in the script. They expose no global." :
                    "Check syntax, DOM references and declared state keys."
                self.fail("App script failed" + (line.map { " near script line " + String(max(1,$0 - offset)) } ?? "") + ". " + hint)
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = initialNavigation && action.targetFrame?.isMainFrame == true && action.request.url?.absoluteString == "about:blank"
        initialNavigation = false
        decisionHandler(allowed ? .allow : .cancel)
        if !allowed { fail("A local app cannot navigate. Handle interaction inside the document.") }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        guard webView === web, frame.isMainFrame, filePanel == nil, ready else { return completionHandler(nil) }
        if isolated, let sample = pendingSample {
            pendingSample = nil
            return completionHandler([sample])
        }
        #if DEBUG
        if isolated { return completionHandler(testSelection) }
        #else
        if isolated { return completionHandler(nil) }
        #endif
        guard let binding = activeBinding(in:webView), let model = projectModel, let window = webView.window else { return completionHandler(nil) }
        let finish:([URL]?) -> Void = { urls in completionHandler(binding.current() ? urls : nil) }
        #if DEBUG
        if privateClipboard { return finish(chooseTestFiles?()) }
        #endif
        let picker = AttachmentPicker(model:model, owner:binding.id, multiple:parameters.allowsMultipleSelection)
        if let menu = picker.menu() {
            menu.popUp(positioning:nil, at:webView.convert(window.mouseLocationOutsideOfEventStream,from:nil), in:webView)
            guard binding.current() else { return completionHandler(nil) }
            switch picker.choice {
            case .cancelled: return completionHandler(nil)
            case .attached(let items):
                do { finish(try picker.files(items)) }
                catch {
                    completionHandler(nil)
                    onFileError?("无法读取所选附件。请重新选择。","Unable to read the selected attachments. Choose again.")
                }
                return
            case .finder: break
            }
        }
        Diagnostics.record("card_file", ["stage":"open_panel"])
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        filePanel = panel
        panel.begin { [weak self] response in
            self?.filePanel = nil
            finish(response == .OK && webView.window === window ? panel.urls : nil)
        }
    }

    private func reply(to job:String?, status:String) {
        guard let job, !job.isEmpty else { return }
        web?.callAsyncJavaScript("dispatchEvent(new CustomEvent('orvlet-receipt',{detail:JSON.stringify({job,status})}))",
            arguments:["job":job,"status":status],in:nil,in:.page) { _ in }
    }

    private func finishExportJob(_ status:String) {
        reply(to:exportJob,status:status)
        exportJob = nil
    }

    private func fileError(_ zh:String, _ en:String, status:String = "NotReadableError") {
        exportResult = .failed
        finishExportJob(status)
        if isolated || privateClipboard { return fail(en) }
        Diagnostics.record("card_file", ["stage":"export_failed"])
        onFileError?(zh,en)
    }

    private func offerExport(_ name: String, base64: String) {
        guard ready, filePanel == nil, let operation = exportID else { return }
        guard let output = WorkflowOutput.exported(name:name,base64:base64) else {
            return fileError("请检查文件名、类型和大小，导出上限为 32 MiB。","Check the filename, type and size. The export limit is 32 MiB.")
        }
        exportResult = .generated(output)
        if isolated { return finishExportJob("generated") }
        if privateClipboard { return }
        guard mount?.ready() == true, web?.window != nil else { return finishExport(to:nil) }
        Diagnostics.record("card_file", ["stage":"save_panel"])
        let panel = output.savePanel()
        filePanel = panel
        panel.begin { [weak self] response in
            guard let self, self.exportID == operation, self.filePanel === panel else { return }
            self.filePanel = nil
            self.finishExport(to:response == .OK && self.mount?.ready() == true ? panel.url : nil)
        }
    }

    func finishExport(to destination: URL?) {
        guard case .generated(let output) = exportResult else { return }
        guard let destination else {
            exportResult = .cancelled
            finishExportJob("AbortError")
            Diagnostics.record("card_file", ["stage":"cancelled"])
            return
        }
        do {
            try output.writeVerified(to:destination)
            exportResult = .saved
            finishExportJob("saved")
            Diagnostics.record("card_file", ["stage":"saved"])
        } catch { fileError("未能确认文件已保存，请检查保存位置。","Could not verify the saved file. Check the destination.",status:"NotWritableError") }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail("WebKit stopped the app. Reduce its resource use.")
    }

    private(set) var issueKind = CardCheckFailure.script
    private func fail(_ message: String, kind:CardCheckFailure = .script) {
        guard issue == nil else { return }
        capturePanel?.dismiss()
        capturePanel = nil
        preview?.dismiss()
        issueKind = kind
        issue = message
        let wasActive = activity.phase != .idle
        let report = onError
        if wasActive {
            activity.update(.idle,reading:"",pulse:0,toggle:false)
            onActivity?(.idle)
        }
        onDispose?()
        report?(message)
        if wasActive { invalidate() }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let web, message.webView === web, message.frameInfo.isMainFrame,
              let body = message.body as? [String:Any] else { return }
        if let visible = body["stopVisible"] as? Bool {
            hasStopControl = visible
            projectModel?.objectWillChange.send()
            return
        }
        if let signal = body["activity"] as? [String:Any] {
            receiveActivity(signal)
            return
        }
        if body["preview"] != nil || body["read"] != nil {
            handleProjectRead(body, web:web)
            return
        }
        if let job = body["paste"] as? String, let control = body["control"] as? String {
            requestPaste(job,textOnly:body["textOnly"] as? Bool == true,step:body["step"] as? String,
                         control:control,declared:body["declared"] as? String ?? "",web:web)
            return
        }
        if isolated, body["clipboardRejected"] as? Bool == true {
            fail("Clipboard writes require a real click with a clipboard check.",kind:.clipboard)
            return
        }
        if let job = body["clipboardStart"] as? String {
            guard ready, isolated || (mount?.ready() == true && projectActive?() == true) else { return }
            pendingCopy = (job,copyBoard.changeCount)
            return
        }
        if body["clipboard"] as? Bool == true {
            handleCopy(body,web:web)
            return
        }
        if let id = body["operation"] as? Int {
            guard ready, filePanel == nil, !isolated || body["step"] as? String == probeStep else {
                if body["fileStart"] as? Bool == true { reply(to:body["job"] as? String,status:"NotAllowedError") }
                else if id == exportID, exportResult == nil { finishExportJob("AbortError") }
                return
            }
            if body["fileStart"] as? Bool == true {
                finishExportJob("AbortError")
                exportJob = body["job"] as? String
                exportID = id
                exportResult = nil
                exportControl = body["control"] as? String
                return
            }
            guard id == exportID, exportResult == nil, body["control"] as? String == exportControl else { return }
        }
        if body["downloadFailed"] != nil {
            fileError("无法导出，请使用不超过 32 MiB 的本地文件。","Use a local file of up to 32 MiB for export.")
        } else if let name = body["filename"] as? String, let base64 = body["base64"] as? String {
            offerExport(name,base64:base64)
        } else if let field = body["field"] as? String, let value = body["value"] as? String {
            fieldChanged?(field,value)
        } else if body["stop"] as? Bool == true { stop?() }
        else if let name = body["action"] as? String, let fields = body["fields"] as? [String:String] {
            action?(name,fields)
        } else if let raw = body["patch"] as? String {
            var status = "InvalidStateError"
            defer { reply(to:body["saveJob"] as? String,status:status) }
            guard raw.utf8.count <= CardProgram.storageBudget * 6, let patch = try? JSONDecoder().decode([String:String].self,from:Data(raw.utf8)),
                  patch.keys.allSatisfy({ state[$0] != nil && !readOnly.contains($0) }), CardProgram.fits(state.merging(patch) { _,new in new }) else {
                status = "QuotaExceededError"
                if isolated { fail("Save declared keys within the card storage budget.") }
                else { onFileError?("未保存，请检查字段和存储空间。","Not saved. Check the fields and storage space.") }
                return
            }
            let changes = patch.filter { state[$0.key] != $0.value }
            if !changes.isEmpty, !(persist?(changes) ?? isolated) {
                if isolated { fail("This card changed. Reopen it to continue.") }
                else { onFileError?("更改未保存。请检查卡片版本和存储后重试。","Not saved. Check the card version and storage before retrying.") }
                return
            }
            state.merge(changes) { _, new in new }
            if isolated, !probeStep.isEmpty {
                if !changes.isEmpty { probeStateChanged = true }
                if body["gesture"] as? String == probeStep { probeSavedKeys.formUnion(patch.keys) }
            }
            status = "saved"
        } else if body["error"] != nil { fail("App event failed. Check your handlers and saved state keys.") }
        else if let focus = body["focus"] as? Bool { interaction?(focus) }
        else if let height = body["height"] as? Double, height.isFinite, height > 0,
                let width = body["requiredWidth"] as? Double, width.isFinite {
            let viewport = body["viewport"] as? Bool == true
            // The proposed height is a starting viewport. Once normal flow
            // has been measured it need not reserve an empty bottom half.
            let minimum = !viewport ? 100 : (program?.height ?? 100)
            onLayout?(max(minimum, min(900, height)), width, viewport)
        }
    }

    func observe(_ model: AppModel, viewID: UUID, artifact: UUID) {
        turns = model.work.artifact(artifact)?.displayHistory ?? []
        subscription = model.$workJobTokens.map { $0[artifact] }.removeDuplicates().sink { [weak self, weak model] token in
            guard let self else { return }
            self.operation = nil
            guard let token, token.workflowOwner == nil || token.workflowOwner == viewID else { return }
            self.operation = token.events.sink { [weak self, weak model] event in
                guard let self, let model, let view = model.work.view(viewID), view.selected == artifact, view.closed != true,
                      let surface = model.sideTasks.first(where:{ $0.id == viewID })?.taskSurface,
                      surface.markup.program == self.program else { return }
                let phase: String
                var text = ""
                var failure: [String:Any]?
                switch event {
                case .started: phase = "started"
                case .progress(let preview): phase = "progress"; text = preview
                case .completed(let result): phase = "completed"; text = result
                case .failed(let cause):
                    phase = "failed"
                    failure = cause.details(model.settings.commandBarLanguage)
                case .cancelled: phase = "cancelled"
                }
                self.update(surface.state, phase:phase, text:text, action:token.action, runID:token.id.uuidString,
                            history:phase == "completed" ? model.work.artifact(artifact)?.displayHistory : nil,
                            failure:failure)
            }
        }
    }

    func update(_ values: [String:String], phase: String = "state", text: String = "", action: String = "",
                runID: String = "", history: [CardTurn]? = nil, failure: [String:Any]? = nil) {
        let changes = values.filter { state[$0.key] != $0.value }
        guard !changes.isEmpty || phase != "state" else { return }
        state = values
        var detail: [String:Any] = ["changes":changes, "phase":phase, "text":text, "action":action, "runID":runID]
        detail["error"] = failure
        if let history {
            turns = history
            detail["turns"] = history.map { ["input":$0.input,"output":$0.output] }
        }
        if ready { dispatch(detail) }
        else { pendingUpdates.append(detail) }
    }

    private func dispatch(_ detail: [String:Any]) {
        web?.callAsyncJavaScript("window.dispatchEvent(new CustomEvent('orvlet-update',{detail:update}));",
            arguments:["update":detail], in:nil, in:.page) { [weak self] result in
                if case .failure = result, self?.web != nil { self?.fail("The app could not display an update.") }
            }
    }

    func toggleActivity() {
        guard activity.canToggle, activity.phase != .idle, issue == nil, ready else { return }
        web?.evaluateJavaScript("dispatchEvent(new Event('ferrila-toggle'))", completionHandler:nil)
    }

    func invalidate() {
        finishExportJob("AbortError")
        fileOffer = nil
        pasteJob?.cancel()
        pasteMenu?.cancelTracking()
        pendingSample = nil
        for file in probeFiles { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
        probeFiles.removeAll()
        onDispose?()
        onDispose = nil
        onActivity = nil
        activity.toggle = nil
        web?.evaluateJavaScript("dispatchEvent(new Event('ferrila-dispose'))", completionHandler:nil)
        pendingCopy = nil
        ownedClipboard?.releaseGlobally()
        ownedClipboard = nil
        capturePanel?.dismiss()
        capturePanel = nil
        preview?.dismiss()
        preview = nil
        projectActive = nil
        projectModel = nil
        probePreview = nil
        mount = nil
        clipboardReceipt = nil
        copyControl = nil
        exportID = nil
        filePanel?.cancel(nil)
        filePanel = nil
        subscription = nil
        operation = nil
        stop = nil
        pendingUpdates.removeAll()
        web?.configuration.userContentController.removeScriptMessageHandler(forName:"app",contentWorld:Self.world)
        web?.configuration.userContentController.removeScriptMessageHandler(forName:"filePickers",contentWorld:Self.world)
        web?.stopLoading()
        if activity.phase != .idle || schedulingActive || didRun {
            web?.loadHTMLString("",baseURL:nil)
        }
        web?.navigationDelegate = nil
        web?.uiDelegate = nil
        web = nil
        action = nil
        fieldChanged = nil
        persist = nil
        onFileError = nil
        onError = nil
        interaction = nil
        onLayout = nil
    }
}

@MainActor struct CardAppView {
    let model: AppModel
    let task: SideTask
    var interaction: (Bool) -> Void = { _ in }

    @MainActor final class Coordinator {
        var session = CardAppSession()
        var selected: UUID?
    }
    func mount(_ container: NSView, coordinator: Coordinator) {
        let session = coordinator.session
        #if DEBUG
        session.privateClipboard = model.isLiveTest
        #endif
        session.interfaceLanguage = CommandBarLanguage(interfaceLanguage:model.settings.preferredInterfaceLanguage)
        let id = task.id
        let app = task.presentation.program
        let web = session.makeView(explicitActions: task.taskSurface?.explicitActions ?? [],
                                   observeStop: app?.live == true && task.modelWorkflow != nil)
        let selected = model.work.view(id)?.selected
        coordinator.selected = selected
        let mount = ProjectSurface.Mount(web, id:id) { [weak session, weak model] in
            guard let session, let model else { return false }
            return session.ready && session.issue == nil && model.work.view(id)?.selected == selected &&
                model.sideTasks.first(where:{ $0.id == id })?.presentation.program == app
        }
        session.mount = mount
        (web as? CardObjectView)?.objects.model = model
        (web as? CardObjectView)?.objects.mount = mount
        session.activity.toggle = { [weak session, weak mount] in
            guard mount?.ready() == true else { return }
            session?.toggleActivity()
        }
        session.onActivity = { [weak session, weak model, weak web] phase in
            guard let session, let model, session.issue == nil || phase == .idle,
                  model.work.view(id)?.selected == selected, model.work.view(id)?.closed != true,
                  model.sideTasks.contains(where: { $0.id == id && !$0.hidden && $0.presentation.program == app })
            else { return }
            if session.schedulingActive != (phase == .running) {
                session.schedulingActive = phase == .running
                web?.configuration.preferences.inactiveSchedulingPolicy = session.schedulingActive ? .none : .throttle
            }
            if phase == .idle {
                if model.projectActivities[id] === session.activity { model.projectActivities[id] = nil }
                model.floatingWindows.endActivity(id, session:session)
            } else if model.projectActivities[id] !== session.activity {
                model.projectActivities[id] = session.activity
            }
        }
        session.onDispose = { [weak model, weak session] in
            if let selected, let model, model.cardLinks.contains(where:{ $0.source.endpoint.result==selected }) {
                Task { @MainActor [weak model] in
                    guard let model else { return }
                    for bridge in model.transferBridges { model.refreshLinks(in:bridge,from:selected) }
                }
            }
            guard let model, let session, model.projectActivities[id] === session.activity else { return }
            model.projectActivities[id] = nil
        }
        if let selected {
            session.bindDevices(model) { [weak model, weak mount] in
                guard let model, let mount, let view = model.work.view(id), !view.hidden, view.closed != true,
                      view.selected == selected, model.work.snapshot.trash?[id] == nil,
                      model.sideTasks.contains(where: { $0.id == id && !$0.hidden && $0.presentation.program == app })
                else { return false }
                return model.detachedIDs.contains(id) ||
                    (!model.collapsed && !model.taskShelfVisible && model.selectedTaskID == mount.id)
            }
        }
        model.projectMounts.add(mount)
        session.onReady = { [weak model, weak web, weak mount] in
            guard let model, let web, web.window != nil, mount?.ready() == true,
                  web.bounds.width > 50, web.bounds.height > 40 else { return }
            model.floatingWindows.takePosition(id)?.apply(to:web,selected:selected)
            model.captureLibraryDocument(web, id: id)
            if let bridge=(web as? CardObjectView)?.objects { model.connectTransfers(bridge) }
        }
        session.readOnly = task.taskSurface?.hostOutputKeys ?? []
        session.accent = model.settings.theme.hex
        session.reduceMotion = model.motionReduced
        if let selected {
            session.drafts = model.work.draftFields(for:selected)
            session.fieldChanged = { [weak model] field,value in
                guard let model, let view = model.work.view(id), view.closed != true, view.selected == selected,
                      model.sideTasks.first(where:{ $0.id == id })?.presentation.program == app else { return }
                model.work.rememberField(field, value:value, in:selected)
            }
        }
        session.action = { [weak model] name,fields in
            guard let model, let selected, let view = model.work.view(id), view.selected == selected,
                  view.closed != true, let current = model.sideTasks.first(where: { $0.id == id })?.taskSurface,
                  current.markup.program == app, current.actions.contains(where: { $0.id == name }),
                  Set(fields.keys).isSubset(of:Set(current.fields)) else { return }
            model.cardAction(id,action:name,value:JSONText.encode(fields))
        }
        session.interaction = interaction
        session.onLayout = { [weak model, weak web] height, width, viewport in
            guard let model, let window = web?.window, model.work.view(id)?.selected == selected,
                  model.sideTasks.first(where: { $0.id == id })?.presentation.program == app else { return }
            if model.detachedIDs.contains(id) {
                guard window === model.floatingWindows.panel(for: id) else { return }
                model.floatingWindows.fitDocument(id, height: height, requiredWidth: width)
            } else if model.selectedTaskID == id && !model.collapsed {
                model.measureAttachedProject(id, height: height, viewport: viewport)
            }
        }
        session.onFileError = { [weak model] zh,en in
            guard let model, model.work.view(id)?.selected == selected else { return }
            model.attachmentIssue = (id, model.userText(zh,en))
        }
        session.onError = { [weak model] _ in
            guard let model, let i = model.sideTasks.firstIndex(where:{ $0.id == id && $0.presentation.program == app }) else { return }
            model.sideTasks[i].interfaceIssue = model.userText("卡片运行出错，请重新打开或修改。","Card failed. Reopen or edit it.")
        }
        session.persist = { [weak model, weak session] changes in
            guard let model, let selected, let view = model.work.view(id), view.selected == selected,
                  view.closed != true, let item = model.work.artifact(selected),
                  (view.markup ?? model.work.design(selected)?.markup)?.program == app,
                  changes.keys.allSatisfy({ item.values[$0] != nil && item.values[$0] == session?.state[$0] }),
                  let surface = model.sideTasks.first(where:{ $0.id == id })?.taskSurface,
                  (try? model.work.saveAppChanges(changes,surface:surface,view:view,item:item)) != nil
            else { return false }
            model.projectWorkResult(selected)
            return true
        }
        web.frame = container.bounds
        web.autoresizingMask = [.width,.height]
        container.addSubview(web)
        session.load(task.presentation,state:task.taskSurface?.state ?? [:])
        if app?.live == true, let selected {
            session.observe(model,viewID:id,artifact:selected)
            session.stop = { [weak model] in
                guard let model, let view = model.work.view(id), view.selected == selected, view.closed != true,
                      model.sideTasks.first(where: { $0.id == id })?.presentation.program == app,
                      let token = model.workJobTokens[selected], token.workflowOwner == id else { return }
                model.cancelWorkflow(in:view)
            }
        }
    }

    func update(_ container: NSView, coordinator: Coordinator) {
        coordinator.session.interaction = interaction
        let bindingsChanged = coordinator.session.explicitActions != (task.taskSurface?.explicitActions ?? [])
        if !bindingsChanged, task.presentation.program?.live == true, coordinator.selected == model.work.view(task.id)?.selected,
           let surface = task.taskSurface, surface.state.keys == coordinator.session.state.keys {
            coordinator.session.readOnly = surface.hostOutputKeys
            coordinator.session.update(surface.state)
            return
        }
        guard bindingsChanged || coordinator.selected != model.work.view(task.id)?.selected ||
              coordinator.session.state != (task.taskSurface?.state ?? [:]) else { return }
        coordinator.session.invalidate()
        container.subviews.forEach { $0.removeFromSuperview() }
        coordinator.session = CardAppSession()
        mount(container,coordinator:coordinator)
    }
}
