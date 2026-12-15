import SwiftUI
import WebKit
import UniformTypeIdentifiers
import Combine

@MainActor
final class CardAppSession: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private static let world = WKContentWorld.world(name:"orvlet.observer")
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
            guard let model = projectModel, hasActiveProject, let mount, let container = web.superview,
                  preview?.superview == nil, capturePanel?.superview == nil, let task = model.sideTasks.first(where: { $0.id == mount.id }) else { return }
            if capability != .camera {
                let capture = ProjectCapture(model:model,device:capability) { [weak self] in self?.hasActiveProject == true }
                capturePanel = capture
                capture.present(in:container)
                return
            }
            let panel = ProjectPreview(model:model,title:String(task.title.prefix(64)),transform:transform) { [weak self] in
                self?.hasActiveProject == true
            }
            preview = panel
            panel.present(in:container)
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
    // The observer spends a real click once. Clipboard reads additionally
    // require native approval and return only re-encoded image pixels.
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
      const read = () => new Promise((resolve,reject)=>{
        const job=crypto.getRandomValues(new Uint32Array(4)).join('-');
        const timeout=setTimeout(()=>reply({detail:job}),60000);
        const reply=event=>{
          if (event.detail!==job && event.detail?.job!==job) return;
          clearTimeout(timeout);
          removeEventListener('card-paste-reply',reply);
          const files=event.detail.files;
          if (!files) return reject(new DOMException('Paste unavailable','NotAllowedError'));
          resolve(files.map(file=>new Item({[file.type]:file})));
        };
        addEventListener('card-paste-reply',reply);
        dispatchEvent(new CustomEvent('card-paste',{detail:job}));
      });
      Object.defineProperty(window,'ClipboardItem',{value:Item});
      Object.defineProperty(navigator,'clipboard',{value:Object.freeze({
        read,write,writeText:text=>write([new Item({'text/plain':String(text)})])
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
    addEventListener('card-paste',event=>{
      const job=event.detail;
      if (typeof job!=='string' || !job || job.length>64) return;
      if (!clipboardClick()) return dispatchEvent(new CustomEvent('card-paste-reply',{detail:job}));
      click=null;
      send({paste:job,step:window.fileProbeStep||''});
    },true);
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
    #if DEBUG
    var testPasteMenu: ((NSMenu) -> Bool)?
    #endif

    private var acceptsPaste: Bool {
        ready && hasActiveProject && mount?.ready() == true && web?.window?.ignoresMouseEvents == false &&
            preview?.superview == nil && capturePanel?.superview == nil && filePanel == nil
    }

    private func confirmPaste(in web: WKWebView) -> Bool {
        guard pasteMenu == nil, let window = web.window else { return false }
        // The web page controls its own labels. Only a native selection grants the read.
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle:interfaceLanguage.text("允许粘贴图片","Allow Image Paste"),action:nil,keyEquivalent:"")
        #if DEBUG
        if privateClipboard { return testPasteMenu?(menu) == true }
        #endif
        pasteMenu = menu
        defer { pasteMenu = nil }
        return menu.popUp(positioning:nil, at:web.convert(window.mouseLocationOutsideOfEventStream,from:nil), in:web)
    }

    private func requestImagePaste(_ job:String, step:String?, web:WKWebView) {
        if isolated {
            guard ready, step == probeStep, let sample = pendingSample else { return denyPaste(job,web:web) }
            pendingSample = nil
            deliverPaste([.file(sample)],job:job,web:web)
            return
        }
        guard acceptsPaste, let model = projectModel, let mount, let window = web.window else {
            return denyPaste(job,web:web)
        }
        let board = copyBoard, version = board.changeCount
        guard confirmPaste(in:web), acceptsPaste, web.window === window, self.web === web,
              board.changeCount == version, let inputs = try? model.pasteInputs(from:board,to:mount.id),
              board.changeCount == version, inputs.allSatisfy(\.mayBeImage) else { return denyPaste(job,web:web) }
        deliverPaste(inputs,job:job,web:web)
    }

    private func denyPaste(_ job:String, web:WKWebView) {
        web.callAsyncJavaScript("dispatchEvent(new CustomEvent('card-paste-reply',{detail:job}))",
                                arguments:["job":job],in:nil,in:.page) { _ in }
    }

    func offerImagePaste(_ inputs:[AttachmentStore.Input]) -> Bool {
        guard acceptsPaste, let web, inputs.allSatisfy(\.mayBeImage) else { return false }
        deliverPaste(inputs,job:nil,web:web)
        return true
    }

    // Cmd+V and the approved button share a single conversion. Keep the original
    // inputs for the tray if the focused document declines the paste.
    private func deliverPaste(_ inputs:[AttachmentStore.Input], job:String?, web:WKWebView) {
        Task { [weak self, weak web, weak window = web.window] in
            let images = try? await WorkflowMedia.pasteImages(inputs)
            guard let self, let web, let window, self.web === web, web.window === window,
                  self.isolated || self.acceptsPaste else {
                if let job, let web { self?.denyPaste(job,web:web) }
                return
            }
            if let images {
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
                        return !(document.activeElement||document.body).dispatchEvent(event);
                        """,arguments:["images":images,"job":job ?? ""],in:nil,contentWorld:.page)
                    if handled as? Bool == true { return }
                } catch {
                    if let job { self.denyPaste(job,web:web) }
                    self.onFileError?("未能确认图片已粘贴，请检查卡片。","Couldn’t confirm the paste. Check the card.")
                    return
                }
            }
            if let job { return self.denyPaste(job,web:web) }
            guard self.acceptsPaste, let model = self.projectModel, let id = self.mount?.id else { return }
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
            guard let comma = value.firstIndex(of:","), value[..<comma].hasSuffix(";base64"),
                  let data = Data(base64Encoded:String(value[value.index(after:comma)...])) else {
                throw ToolArgumentError(path:"$.app.checks",issue:"Supply plain text or a valid base64 data URL.")
            }
            bytes = data
        } else { bytes = Data(value.utf8) }
        let file = try AttachmentDrag.stage(name:name) { try bytes.write(to:$0) }
        probeFiles.append(file)
        pendingSample = file
    }

    private(set) var probeStep = ""
    func beginFileProbe() {
        pendingCopy = nil
        clipboardReceipt = nil
        copyControl = nil
        probeStep = UUID().uuidString
        exportResult = nil
        exportControl = nil
        exportID = nil
    }
    var onFileError: ((String,String) -> Void)?
    private var filePanel: NSSavePanel?
    var interfaceLanguage = CommandBarLanguage.automatic
    private static let exportLimit = 32 * 1024 * 1024
    #if DEBUG
    var testSelection: [URL]?
    #endif
    var persist: (([String:String]) -> Bool)?
    var action: ((String,[String:String]) -> Void)?
    var onError: ((String) -> Void)?
    var onReady: (() -> Void)?
    var onLayout: ((Double, Double) -> Void)?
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
      return height ? {height,requiredWidth:overflow>innerWidth+2 ? width : 0} : null;
    }
    """

    func makeView() -> WKWebView {
        let config = WKWebViewConfiguration()
        CardVisibility.install(config,world:Self.world)
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        if isolated { config.preferences.inactiveSchedulingPolicy = .none }
        config.userContentController.add(self, contentWorld:Self.world, name:"app")
        let observer = """
        (() => {
          const send = message => window.webkit.messageHandlers.app.postMessage(message);
          const isolated = \(isolated ? "true" : "false");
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
            if (!event.isTrusted || !input.matches?.('textarea[data-field],input[data-field]') ||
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
          \(Self.clipboardObserver)
          function claim(name) {
            const active = click;
            if (!active || active.event.eventPhase === Event.NONE) return;
            click = null;
            const binding = {name, operation:++operation, control:active.binding,
                             step:window.fileProbeStep || ''};
            send({...binding,fileStart:true});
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
              if (!click?.control.matches('[data-download]')) return;
              const binding = claim(name);
              if (binding) pending = {job,binding};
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
            if (key.key === 'Enter' && !key.shiftKey && !key.altKey &&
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
            if (button.dataset.action === 'process' && !button.matches('button,[role=button],input[type=button]')) return;
            if (!event.isTrusted && !forwarded(button)) return;
            keyEvent = null;
            if (button.hasAttribute('data-stop')) { send({stop:true}); return; }
            if (button.hasAttribute('data-action')) {
              send({action:button.dataset.action,fields:readFields()});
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
            const transform = window.previewTransform(control);
            const message = {preview:control.dataset.devicePreview};
            if (transform !== undefined) message.transform = transform;
            send(message);
          },true);
          addEventListener('ferrila-preview', () => {
            if (click && click.event.eventPhase !== Event.NONE && eligible(click.control))
              send({preview:'camera'});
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
            if (typeof e.detail === 'string' && e.detail.length <= \(CardProgram.storageBudget * 6)) send({patch:e.detail}); else send({error:true});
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
            if (last && last.w===innerWidth && last.requiredWidth===size.requiredWidth) {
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
        let view = WKWebView(frame:.zero,configuration:config)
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
        let source = """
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
        document.body.innerHTML = fragment;
        \(CardSymbols.titles)
        // Detached download links do not bubble clicks to the document.
        const fileEvent = detail => window.dispatchEvent(new CustomEvent('orvlet-download',{detail:JSON.stringify(detail)}));
        const exportFile = async (name,content) => {
          const job = crypto.getRandomValues(new Uint32Array(4)).join('-');
          fileEvent({start:true,name,job});
          let url;
          try {
            const blob = await content;
            if (blob instanceof Blob) url = URL.createObjectURL(blob);
            fileEvent({job,url:url || blob});
          } catch { fileEvent({job}); }
          finally { if (url) URL.revokeObjectURL(url); }
        };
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
          }
          Object.assign(state,values);
          window.dispatchEvent(new CustomEvent('orvlet-save',{detail:JSON.stringify(values)}));
        };
        const turns = initialTurns;
        const handlers = new Set();
        const onUpdate = callback => { handlers.add(callback); return () => handlers.delete(callback); };
        window.addEventListener('orvlet-update', ({detail}) => {
          for (const [key,value] of Object.entries(detail.changes)) {
            if (Object.hasOwn(state,key)) state[key]=value;
          }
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
        await (async () => {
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
                let listens = try await webView.callAsyncJavaScript(source,arguments:["probing":self.isolated,"reduceMotion":self.reduceMotion,"resources":(program.resources ?? [:]).mapValues(\.dataURL),"fragment":program.html,"styles":program.css ?? "",
                    "state":self.state,"watchKey":self.observeInputRead ?? "","protectedKeys":Array(self.readOnly),"drafts":self.drafts,"accent":self.accent,"initialTurns":self.turns.map { ["input":$0.input,"output":$0.output] }],in:nil,contentWorld:.page)
                guard self.web === webView else { return }
                if program.live == true && (listens as? Bool) != true {
                    return self.fail("Register onUpdate in a live app to render changes without reloading.")
                }
                self.ready = true
                for update in self.pendingUpdates { self.dispatch(update) }
                self.pendingUpdates.removeAll()
                self.onReady?()
            } catch {
                let line = (error as NSError).userInfo["WKJavaScriptExceptionLineNumber"] as? Int
                self.fail("App script failed" + (line.map { " near script line " + String(max(1,$0 - 26)) } ?? "") + ". Check syntax, DOM references and declared state keys.")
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
        if isolated || privateClipboard { return completionHandler(testSelection) }
        #else
        if isolated { return completionHandler(nil) }
        #endif
        guard mount?.ready() == true, let window = webView.window else { return completionHandler(nil) }
        if let model = projectModel, let mount, hasActiveProject {
            let picker = AttachmentPicker(model:model, owner:mount.id, multiple:parameters.allowsMultipleSelection)
            if let menu = picker.menu() {
                menu.popUp(positioning:nil, at:webView.convert(window.mouseLocationOutsideOfEventStream,from:nil), in:webView)
                guard web === webView, mount.ready(), hasActiveProject else { return completionHandler(nil) }
                switch picker.choice {
                case .cancelled: return completionHandler(nil)
                case .attached(let items):
                    do { completionHandler(try picker.files(items)) }
                    catch {
                        completionHandler(nil)
                        onFileError?("无法读取所选附件。请重新选择。","Unable to read the selected attachments. Choose again.")
                    }
                    return
                case .finder: break
                }
            }
        }
        Diagnostics.record("card_file", ["stage":"open_panel"])
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        filePanel = panel
        panel.begin { [weak self] response in
            self?.filePanel = nil
            completionHandler(response == .OK && self?.web === webView && self?.mount?.ready() == true && webView.window === window ? panel.urls : nil)
        }
    }

    private func fileError(_ zh:String, _ en:String) {
        exportResult = .failed
        if isolated || privateClipboard { return fail(en) }
        Diagnostics.record("card_file", ["stage":"export_failed"])
        onFileError?(zh,en)
    }

    private func offerExport(_ name: String, base64: String) {
        guard ready, filePanel == nil, let operation = exportID else { return }
        guard !name.isEmpty, name.utf8.count <= 200, !name.hasPrefix("."),
              !name.contains(where: { "/:\\".contains($0) || $0.isNewline }),
              name.rangeOfCharacter(from:.controlCharacters) == nil,
              base64.utf8.count <= ((Self.exportLimit + 2) / 3) * 4,
              let data = Data(base64Encoded:base64), !data.isEmpty, data.count <= Self.exportLimit
        else { return fileError("请检查文件名和大小，导出上限为 32 MiB。","Check the filename and file size. The export limit is 32 MiB.") }
        let output = WorkflowOutput(filename:name,data:data)
        do { try output.verifyPreview() }
        catch { return fileError("导出内容与文件类型不符。","The exported content does not match its file type.") }
        exportResult = .generated(output)
        if isolated || privateClipboard { return }
        guard mount?.ready() == true, web?.window != nil else { return }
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
            Diagnostics.record("card_file", ["stage":"cancelled"])
            return
        }
        do {
            try output.writeVerified(to:destination)
            exportResult = .saved
            Diagnostics.record("card_file", ["stage":"saved"])
        } catch { fileError("未能确认文件已保存，请检查保存位置。","Could not verify the saved file. Check the destination.") }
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
        if let signal = body["activity"] as? [String:Any] {
            receiveActivity(signal)
            return
        }
        if body["preview"] != nil || body["read"] != nil {
            handleProjectRead(body, web:web)
            return
        }
        if let job = body["paste"] as? String {
            requestImagePaste(job,step:body["step"] as? String,web:web)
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
            guard ready, filePanel == nil, !isolated || body["step"] as? String == probeStep else { return }
            if body["fileStart"] as? Bool == true {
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
            guard raw.utf8.count <= CardProgram.storageBudget * 6, let patch = try? JSONDecoder().decode([String:String].self,from:Data(raw.utf8)),
                  patch.keys.allSatisfy({ state[$0] != nil && !readOnly.contains($0) }), CardProgram.fits(state.merging(patch) { _,new in new }) else {
                return fail("Save declared keys within the card storage budget.")
            }
            let changes = patch.filter { state[$0.key] != $0.value }
            guard !changes.isEmpty else { return }
            guard persist?(changes) ?? isolated else { return fail("This card changed. Reopen it to continue.") }
            state.merge(changes) { _, new in new }
        } else if body["error"] != nil { fail("App event failed. Check your handlers and saved state keys.") }
        else if let focus = body["focus"] as? Bool { interaction?(focus) }
        else if let height = body["height"] as? Double, height.isFinite, height > 0,
                let width = body["requiredWidth"] as? Double, width.isFinite {
            onLayout?(max(program?.height ?? 100, min(900, height)), width)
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
                switch event {
                case .started: phase = "started"
                case .progress(let preview): phase = "progress"; text = preview
                case .completed(let result): phase = "completed"; text = result
                case .failed: phase = "failed"
                case .cancelled: phase = "cancelled"
                }
                self.update(surface.state, phase:phase, text:text, action:token.action, runID:token.id.uuidString,
                            history:phase == "completed" ? model.work.artifact(artifact)?.displayHistory : nil)
            }
        }
    }

    func update(_ values: [String:String], phase: String = "state", text: String = "", action: String = "",
                runID: String = "", history: [CardTurn]? = nil) {
        let changes = values.filter { state[$0.key] != $0.value }
        guard !changes.isEmpty || phase != "state" else { return }
        state = values
        var detail: [String:Any] = ["changes":changes, "phase":phase, "text":text, "action":action, "runID":runID]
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
        let web = session.makeView()
        let id = task.id
        let app = task.presentation.program
        let selected = model.work.view(id)?.selected
        coordinator.selected = selected
        let mount = ProjectSurface.Mount(web, id:id) { [weak session, weak model] in
            guard let session, let model else { return false }
            return session.ready && session.issue == nil && model.work.view(id)?.selected == selected &&
                model.sideTasks.first(where:{ $0.id == id })?.presentation.program == app
        }
        session.mount = mount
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
        session.onLayout = { [weak model, weak web] height, width in
            guard let model, let window = web?.window, model.work.view(id)?.selected == selected,
                  model.sideTasks.first(where: { $0.id == id })?.presentation.program == app else { return }
            if model.detachedIDs.contains(id) {
                guard window === model.floatingWindows.panel(for: id) else { return }
                model.floatingWindows.fitDocument(id, height: height, requiredWidth: width)
            } else if model.selectedTaskID == id && !model.collapsed {
                model.fitCardSurface(id, height: height)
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
        if task.presentation.program?.live == true, coordinator.selected == model.work.view(task.id)?.selected,
           let surface = task.taskSurface, surface.state.keys == coordinator.session.state.keys {
            coordinator.session.readOnly = surface.hostOutputKeys
            coordinator.session.update(surface.state)
            return
        }
        guard coordinator.selected != model.work.view(task.id)?.selected ||
              coordinator.session.state != (task.taskSurface?.state ?? [:]) else { return }
        coordinator.session.invalidate()
        container.subviews.forEach { $0.removeFromSuperview() }
        coordinator.session = CardAppSession()
        mount(container,coordinator:coordinator)
    }
}
