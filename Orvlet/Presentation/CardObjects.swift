import AppKit
import UniformTypeIdentifiers
import WebKit

// A card stays usable while a different window is key. Let AppKit deliver
// the original press, including its modifiers and pointer capture, once.
@MainActor class CardContentView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

// Only the mounted view owns a drag. The document can supply bytes, never
// a filesystem destination, a global clipboard read, or a synthetic event.
@MainActor final class CardObjectView: CardContentView {
    let objects = CardObjects()
    private(set) var dragEvent: NSEvent?
    private(set) var pressID = 0
    private var incoming:(binding:CardObjects.Binding,files:[[String:Any]])?

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        objects.install(in:configuration)
        super.init(frame:frame,configuration:configuration)
        objects.web = self
    }
    required init?(coder: NSCoder) { nil }

    // WebKit sometimes wins hit testing over the enclosing SwiftUI drop
    // delegate. Keep local multi-format drags on the same host path there.
    private func dropPoint(_ location:NSPoint) -> [CGFloat] {
        let p=convert(location,from:nil)
        return [p.x/pageZoom,(isFlipped ? p.y : bounds.height-p.y)/pageZoom]
    }

    override func draggingEntered(_ sender:NSDraggingInfo) -> NSDragOperation {
        let board=sender.draggingPasteboard
        guard board.types?.contains(.fileURL)==true,let binding=objects.binding() else {
            return super.draggingEntered(sender)
        }
        incoming=(binding,CardExchange.dragMetadata(board))
        objects.previewDrop(dropPoint(sender.draggingLocation),metadata:incoming?.files ?? [])
        objects.model?.finishSpring(binding.view,accept:false,inside:true)
        return .copy
    }
    override func draggingUpdated(_ sender:NSDraggingInfo) -> NSDragOperation {
        guard let incoming else { return super.draggingUpdated(sender) }
        guard incoming.binding.current() else { return [] }
        objects.previewDrop(dropPoint(sender.draggingLocation),metadata:incoming.files)
        return .copy
    }
    override func draggingExited(_ sender:NSDraggingInfo?) {
        guard let incoming else { return super.draggingExited(sender) }
        self.incoming=nil
        objects.previewDrop(nil)
        objects.model?.finishSpring(incoming.binding.view,accept:false)
    }
    override func prepareForDragOperation(_ sender:NSDraggingInfo) -> Bool {
        incoming?.binding.current() ?? super.prepareForDragOperation(sender)
    }
    override func performDragOperation(_ sender:NSDraggingInfo) -> Bool {
        guard let incoming else { return super.performDragOperation(sender) }
        self.incoming=nil
        return receiveDrop(sender.draggingPasteboard,at:sender.draggingLocation,binding:incoming.binding)
    }
    override func concludeDragOperation(_ sender:NSDraggingInfo?) {
        incoming=nil
        objects.previewDrop(nil)
        super.concludeDragOperation(sender)
    }
    func receiveDrop(_ board:NSPasteboard,at location:NSPoint,binding:CardObjects.Binding) -> Bool {
        guard binding.current(),let model=objects.model,let window,
              let inputs=try? model.pasteInputs(from:board,to:binding.view,text:true), !inputs.isEmpty,
              let lease=objects.freezeDrop(dropPoint(location)) else { return false }
        model.finishSpring(binding.view,accept:true)
        Task { [weak self,weak window] in
            guard let pick=await lease.value,pick>0,let self,let window,self.window===window,binding.current() else { return }
            if !(self.uiDelegate is CardAppSession) {
                guard let (rows,_,restricted)=try? model.resolveTransfer(inputs,drop:true),!restricted else { return }
                self.objects.placeInEditor(rows,point:self.dropPoint(location).map(Double.init),pick:pick)
            } else {
                _=model.handleInputDrop(inputs,to:binding.view,inCard:true,at:location,in:window,pick:pick)
            }
        }
        return true
    }

    override func mouseDown(with event:NSEvent) {
        pressID += 1
        dragEvent = nil
        super.mouseDown(with:event)
    }
    override func mouseDragged(with event:NSEvent) {
        dragEvent = event
        super.mouseDragged(with:event)
    }
    override func mouseUp(with event:NSEvent) {
        dragEvent = nil
        super.mouseUp(with:event)
    }
}

@MainActor final class CardObjects: NSObject, WKScriptMessageHandler, NSDraggingSource {
    static let world = WKContentWorld.world(name:"orvlet.observer")
    private static let script = Bundle.main.url(forResource:"card-objects",withExtension:"js")
        .flatMap { try? String(contentsOf:$0,encoding:.utf8) }
    weak var web: CardObjectView?
    weak var mount: ProjectSurface.Mount?
    weak var model: AppModel?
    private var panel: NSSavePanel?
    var previewPoint:[CGFloat]?
    var menuToken:Int?
    var linkJobs=[String:UUID]()
    var delivered=[String:FileVersion]()
    var publishedReadings=[String:String]()
    private(set) var portFocus=false
    private struct Transfer {
        let token:Int
        let mode:String
        let press:Int
        let binding: Binding
        let clipboardVersion:Int?
    }
    private var pending: Transfer?
    private(set) var editingText = false
    private(set) var hasFocusedObject = false
    #if DEBUG
    var testBoard:NSPasteboard?
    var receiveDrag:((NSPasteboardItem) -> Void)?
    var chooseDestination:((WorkflowOutput) -> URL?)?
    #endif

    func install(in config:WKWebViewConfiguration) {
        guard let script = Self.script else { return }
        let controller = config.userContentController
        controller.add(self,contentWorld:Self.world,name:"objects")
        controller.addUserScript(WKUserScript(source:script,injectionTime:.atDocumentEnd,
                                             forMainFrameOnly:true,in:Self.world))
    }

    struct Binding {
        weak var bridge: CardObjects?
        weak var mount: ProjectSurface.Mount?
        let view:UUID
        let result:UUID
        let revision:Int
        let epoch:String?

        @MainActor func current(allowNewRevision: Bool = false) -> Bool {
            guard let bridge, let mount, bridge.mount === mount, let now = bridge.binding() else { return false }
            return now.view == view && now.result == result && now.epoch == epoch &&
                   (allowNewRevision || now.revision == revision)
        }
    }
    func binding() -> Binding? {
        guard let web, let model, let mount, mount.view === web, mount.ready(), let window = web.window,
              window.isVisible, !window.isMiniaturized, !window.ignoresMouseEvents, window.alphaValue > 0,
              !web.isHiddenOrHasHiddenAncestor, !web.visibleRect.isEmpty, !NSApp.isHidden,
              model.detachedIDs.contains(mount.id) ||
                (!model.collapsed && !model.taskShelfVisible && model.selectedTaskID == mount.id),
              let view = model.work.view(mount.id), !view.hidden, view.closed != true,
              model.work.snapshot.trash?[mount.id] == nil,
              let item = model.work.artifact(view.selected) else { return nil }
        return Binding(bridge:self,mount:mount,view:mount.id,result:item.id,revision:item.revision,
                       epoch:model.preferences.string(forKey:OperationReview.epochKey))
    }

    private var board:NSPasteboard? {
        #if DEBUG
        if model?.isLiveTest == true { return testBoard ?? (web?.uiDelegate as? CardAppSession)?.testClipboard }
        #endif
        return .general
    }
    private func failed() {
        if let model, let mount {
            model.attachmentIssue = (mount.id,model.userText("无法导出当前内容。请检查文件类型和大小。","Couldn’t export this item. Check its type and size."))
        }
    }

    func userContentController(_ controller:WKUserContentController, didReceive message:WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let web, web === message.webView,
              let body = message.body as? [String:Any] else { return }
        if let editing = body["editor"] as? Bool { editingText = editing; return }
        if let port=body["portFocus"] as? Bool { portFocus=port; return }
        if let focused = body["objectFocus"] as? Bool { hasFocusedObject = focused; return }
        if let status = body["fileIssue"] as? String, let binding=binding() {
            if status.isEmpty {
                if model?.attachmentIssue?.target == binding.view { model?.attachmentIssue = nil }
            } else { (web.uiDelegate as? CardAppSession)?.fileIssue(status) }
            return
        }
        guard let binding=binding(), let model else { return }
        #if FERRILA_TRACELAB
        if let tag = body["trace"] as? String {
            if let session = model.traceLab.session, tag == session.token.uuidString,
               let start = body["start"] as? Int64, let end = body["end"] as? Int64,
               (1_000_000_000_000...9_999_999_999_999).contains(start), end >= start,
               end < 10_000_000_000_000 {
                let id = UUID()
                session.record(.init(ts_ms: start, event: .reuse, id: id))
                if body["image"] as? Bool == true { session.record(.init(ts_ms: end, event: .imageReady, id: id)) }
            }
            return
        }
        #endif
        if let key=body["reading"] as? String {
            guard model.cardLinks.contains(where:{ $0.source.endpoint.view==binding.view && $0.source.endpoint.key==key }) else { return }
            publishedReadings[key]=body["value"] as? String
            for bridge in model.transferBridges { model.refreshLinks(in:bridge,from:binding.result) }
            return
        }
        if let token=body["menu"] as? Int, let point=body["point"] as? [Double],point.count==2 {
            showTransferMenu(token,at:point,source:body["link"] as? String,disconnect:body["disconnect"] as? String)
            return
        }
        if body["cancelPick"] as? Bool==true { model.endHandoff(); return }
        if let key=body["disconnect"] as? String { model.disconnectPort(key,in:binding); return }
        if let keys=body["brush"] as? [String] { model.brush(keys,from:binding); return }
        if let id=body["place"] as? String, let pick=body["pick"] as? Int,
           let point=body["point"] as? [Double],point.count==2, let key=body["port"] as? String {
            model.placeHandoff(id,binding:binding,point:point,pick:pick,key:key)
            return
        }
        guard let token = body["token"] as? Int else { return }
        if let mode = body["begin"] as? String, ["drag","copy","save","send","link"].contains(mode) {
            pending = Transfer(token:token,mode:mode,press:web.pressID,binding:binding,
                               clipboardVersion:mode == "copy" ? board?.changeCount : nil)
            return
        }
        guard let transfer = pending, transfer.token == token, transfer.binding.current() else { return }
        pending = nil
        guard let name = body["name"] as? String, let data = body["data"] as? String,
              let output = WorkflowOutput.exported(name:name,base64:data) else { return failed() }
        let type=(body["type"] as? String)?.lowercased() ?? ""
        let mime=type.isEmpty ? CardRepresentation.mime(name) : type
        let alternatives=(body["alternatives"] as? [[String:String]] ?? []).compactMap { row -> CardRepresentation? in
            guard let name=row["name"],WorkFile.safeLeaf(name),let type=row["type"],let text=row["text"],
                  ["text/csv","text/plain"].contains(type) else { return nil }
            return CardRepresentation(name:name,type:type,bytes:Data(text.utf8))
        }
        guard mime.utf8.count<128, mime.contains("/"),alternatives.count<=2,
              alternatives.reduce(0,{ $0+$1.bytes.count })<=AttachmentStore.maximumBytes else { return failed() }
        let info=AttachmentDrag.Export(binding:transfer.mode=="drag" ? binding : nil,type:mime,alternatives:alternatives)
        Task { [weak self] in
            guard let self, await self.current(transfer) else { return }
            do {
                switch transfer.mode {
                case "copy":
                    guard let board = self.board, board.changeCount == transfer.clipboardVersion else { return }
                    let item=try AttachmentDrag.item(output,owner:binding.view,info:info)
                    guard board.changeCount==transfer.clipboardVersion else { return }
                    board.clearContents()
                    guard board.writeObjects([item]) else { return self.failed() }
                case "drag": try self.drag(output,transfer,info:info)
                case "send","link":
                    let first=CardRepresentation(name:name,type:mime,bytes:output.data)
                    var handoff=CardHandoff(source:binding.view,inputs:[.representations([first]+alternatives)],binding:binding)
                    if transfer.mode=="link" {
                        guard let key=body["key"] as? String,
                              let link=model.linkSource(binding,key:key,value:first) else { return self.failed() }
                        handoff.link=link
                    }
                    model.beginHandoff(handoff)
                default:
                    guard let url = await self.destination(output), await self.current(transfer) else { return }
                    try output.writeVerified(to:url)
                }
            } catch { self.failed() }
        }
    }

    private func current(_ transfer:Transfer) async -> Bool {
        guard transfer.binding.current(), let web,
              let ok = try? await web.callAsyncJavaScript("return cardObjects.current(token)",
                arguments:["token":transfer.token],in:nil,contentWorld:Self.world) as? Bool else { return false }
        return ok && transfer.binding.current()
    }
    private func destination(_ output:WorkflowOutput) async -> URL? {
        guard panel == nil, let window = web?.window else { return nil }
        #if DEBUG
        if model?.isLiveTest == true { return chooseDestination?(output) }
        #endif
        let picker = output.savePanel()
        panel = picker
        defer { panel = nil }
        return await picker.beginSheetModal(for:window) == .OK ? picker.url : nil
    }

    private func drag(_ output:WorkflowOutput, _ transfer:Transfer, info:AttachmentDrag.Export) throws {
        guard let web, let event = web.dragEvent, web.pressID == transfer.press, event.window === web.window else { return }
        let item=try AttachmentDrag.item(output,owner:transfer.binding.view,info:info)
        guard let raw=item.string(forType:.fileURL), let url=URL(string:raw) else { throw CocoaError(.fileWriteUnknown) }
        let drag = NSDraggingItem(pasteboardWriter:item)
        let point = web.convert(event.locationInWindow,from:nil)
        let image = NSImage(data:output.data) ?? NSWorkspace.shared.icon(forFile:url.path)
        let scale = min(1,72/max(image.size.width,image.size.height,1))
        let size = NSSize(width:image.size.width*scale,height:image.size.height*scale)
        drag.setDraggingFrame(NSRect(origin:point,size:size),contents:image)
        #if DEBUG
        if model?.isLiveTest == true { receiveDrag?(item); return }
        #endif
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return }
        web.beginDraggingSession(with:[drag],event:event,source:self)
    }
    func draggingSession(_ session:NSDraggingSession, sourceOperationMaskFor context:NSDraggingContext) -> NSDragOperation { .copy }
}
