import AppKit
import UniformTypeIdentifiers
import WebKit

// Only the mounted view owns a drag. The document can supply bytes, never
// a filesystem destination, a global clipboard read, or a synthetic event.
@MainActor final class CardObjectView: WKWebView {
    let objects = CardObjects()
    private(set) var dragEvent: NSEvent?
    private(set) var pressID = 0

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        objects.install(in:configuration)
        super.init(frame:frame,configuration:configuration)
        objects.web = self
    }
    required init?(coder: NSCoder) { nil }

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
    private struct Transfer {
        let token:Int
        let mode:String
        let press:Int
        let binding: Binding
        let clipboardVersion:Int?
    }
    private var pending: Transfer?
    private(set) var editingText = false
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
        guard let binding = binding(), let token = body["token"] as? Int else { return }
        if let mode = body["begin"] as? String, ["drag","copy","save"].contains(mode) {
            pending = Transfer(token:token,mode:mode,press:web.pressID,binding:binding,
                               clipboardVersion:mode == "copy" ? board?.changeCount : nil)
            return
        }
        guard let transfer = pending, transfer.token == token, transfer.binding.current() else { return }
        pending = nil
        guard let name = body["name"] as? String, let data = body["data"] as? String,
              let output = WorkflowOutput.exported(name:name,base64:data) else { return failed() }
        Task { [weak self] in
            guard let self, await self.current(transfer) else { return }
            do {
                switch transfer.mode {
                case "copy":
                    guard let board = self.board, board.changeCount == transfer.clipboardVersion else { return }
                    try output.copy(to:board)
                case "drag": try self.drag(output,transfer)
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

    private func drag(_ output:WorkflowOutput, _ transfer:Transfer) throws {
        guard let web, let event = web.dragEvent, web.pressID == transfer.press, event.window === web.window else { return }
        let url = try AttachmentDrag.export(name:output.filename,owner:transfer.binding.view) { try output.writeVerified(to:$0) }
        let item = NSPasteboardItem()
        guard item.setString(url.absoluteString,forType:.fileURL) else { throw CocoaError(.fileWriteUnknown) }
        if let format = output.clipboardFormat {
            if format == .text, let text = String(data:output.data,encoding:.utf8) { item.setString(text,forType:.string) }
            else { item.setData(output.data,forType:format.type) }
        }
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
