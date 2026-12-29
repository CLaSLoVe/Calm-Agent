import AppKit
import UniformTypeIdentifiers
import WebKit

// An item's representations are alternatives, never extra attachments.
nonisolated struct CardRepresentation: Sendable {
    let name: String
    let type: String
    let bytes: Data

    static func mime(_ name: String) -> String {
        UTType(filenameExtension:(name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
    static func named(_ data:Data, type:UTType, suggested:String?) throws -> Self {
        guard data.count <= AttachmentStore.maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        let ext=type.preferredFilenameExtension ?? "bin"
        var name=suggested.flatMap { !$0.isEmpty && $0==($0 as NSString).lastPathComponent && !$0.contains("\0") && ![".",".."].contains($0) ? $0 : nil } ?? "Item"
        if (name as NSString).pathExtension.isEmpty { name += "."+ext }
        return Self(name:name,type:type.preferredMIMEType ?? mime(name),bytes:data)
    }
    static func offer(_ name:String,type:String?,alternatives:[CardRepresentation]=[]) -> [String:Any] {
        let mime=type ?? Self.mime(name)
        var rows=alternatives.map(\.metadata)
        if mime=="image/svg+xml", !rows.contains(where:{$0["type"]=="image/png"}) {
            rows.append(["name":(name as NSString).deletingPathExtension+".png","type":"image/png"])
        }
        return ["name":name,"type":mime,"alternatives":rows]
    }
    var metadata:[String:String] { ["name":name,"type":type] }
}

extension AttachmentStore.Input {
    nonisolated var displayName:String? {
        switch self {
        case .file(let url): url.lastPathComponent
        case .representations(let options): options.first?.name
        default: nil
        }
    }
    nonisolated func variants(_ index:Int) throws -> [CardRepresentation] {
        switch self {
        case .file: return []
        case .clipboardText(let text): return [.init(name:"Text.txt",type:"text/plain",bytes:Data(text.utf8))]
        case .image(let bytes):
            guard let type=AttachmentStore.imageType(bytes) else { throw CocoaError(.fileReadCorruptFile) }
            return [try .named(bytes,type:type,suggested:"Image-\(index+1)")]
        case .representations(let options): return options
        }
    }
}

@MainActor
enum CardExchange {
    static let accepted:[UTType]=[.fileURL,.url,.image,.text,.data]
    static func read(_ provider:NSItemProvider) async throws -> AttachmentStore.Input {
        let types=provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        func data(_ type:UTType) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier:type.identifier) { bytes,error in
                    if let bytes { continuation.resume(returning:bytes) }
                    else { continuation.resume(throwing:error ?? CocoaError(.fileReadCorruptFile)) }
                }
            }
        }
        if types.contains(.fileURL) {
            let bytes=try await data(.fileURL)
            guard let url=URL(dataRepresentation:bytes,relativeTo:nil),url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
            return .file(url)
        }
        if types.contains(.url), !types.contains(where:{ $0.conforms(to:.image) }),
           let url=URL(dataRepresentation:try await data(.url),relativeTo:nil), !url.isFileURL {
            return .representations([.init(name:"Link.url",type:"text/uri-list",bytes:Data(url.absoluteString.utf8))])
        }
        let typed=types.filter { $0.conforms(to:.data) && !$0.conforms(to:.url) }
        let plain = provider.suggestedName==nil && !typed.contains(where:{ $0.conforms(to:.image) || $0.conforms(to:.delimitedText) || $0.conforms(to:.json) })
            ? typed.first(where:{ $0.conforms(to:.plainText) }) : nil
        guard let type=plain ?? typed.first(where:{ $0 == .svg }) ??
              typed.first(where:{ $0.preferredMIMEType != nil && !$0.conforms(to:.plainText) }) ??
              typed.first(where:{ $0.conforms(to:.plainText) }) ?? typed.first else { throw CocoaError(.fileReadUnknown) }
        let bytes=try await data(type)
        if type == .image {
            guard let suggested=provider.suggestedName,let detected=AttachmentStore.imageType(bytes) else { return .image(bytes) }
            return .representations([try .named(bytes,type:detected,suggested:suggested)])
        }
        if type.conforms(to:.plainText), provider.suggestedName == nil,
           let text=String(data:bytes,encoding:type == .utf16PlainText ? .utf16 : .utf8) { return .clipboardText(text) }
        return .representations([try .named(bytes,type:type,suggested:provider.suggestedName)])
    }

    static func dragMetadata(_ board:NSPasteboard) -> [[String:Any]] {
        (board.pasteboardItems ?? []).flatMap { item -> [[String:Any]] in
            if let path=item.string(forType:.fileURL),let url=URL(string:path),url.isFileURL {
                let info=AttachmentDrag.offers[url.resolvingSymlinksInPath()]
                if let batch=info?.batch {
                    return batch.items.map { CardRepresentation.offer($0.name,type:$0.contentType) }
                }
                return [CardRepresentation.offer(url.lastPathComponent,type:info?.type,alternatives:info?.alternatives ?? [])]
            }
            let options=item.types.compactMap { UTType($0.rawValue)?.preferredMIMEType }
            guard let type=options.first else { return [] }
            return [["name":"","type":type,"alternatives":options.dropFirst().map { ["type":$0,"name":""] }]]
        }
    }
    static func pasteItem(_ item:NSPasteboardItem,text:Bool) throws -> AttachmentStore.Input? {
        if let raw=item.string(forType:.fileURL), let url=URL(string:raw),url.isFileURL,
           FileManager.default.fileExists(atPath:url.path) || item.types.count==1 { return .file(url) }
        let images=item.types.filter { UTType($0.rawValue)?.conforms(to:.image)==true }
        for t in [ClipboardFormat.svg.type]+images where images.contains(t) {
            if let bytes=item.data(forType:t), !bytes.isEmpty,let type=UTType(t.rawValue) {
                if type == .image { return .image(bytes) }
                return .representations([try .named(bytes,type:type,suggested:nil)])
            }
        }
        guard images.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        if text {
            for t in item.types {
                guard let type=UTType(t.rawValue),
                      type.conforms(to:.json) || type.conforms(to:.delimitedText) || type.conforms(to:.pdf) || type.conforms(to:.audio),
                      let data=item.data(forType:t) else { continue }
                return .representations([try .named(data,type:type,suggested:nil)])
            }
            if let value=item.string(forType:.URL), let url=URL(string:value), !url.isFileURL {
                return .representations([.init(name:"Link.url",type:"text/uri-list",bytes:Data(value.utf8))])
            }
            if let string=item.string(forType:.string),!string.isEmpty { return .clipboardText(string) }
        }
        return nil
    }
}

struct CardHandoff {
    let id=UUID()
    let source:UUID
    let inputs:[AttachmentStore.Input]
    var batch:AttachmentBatch?
    var binding:CardObjects.Binding?
    var link:CardLink.Source?
    var moving=false
}

extension AttachmentDrag {
    struct Export {
        var batch:AttachmentBatch?
        var binding:CardObjects.Binding?
        var type:String?
        var alternatives:[CardRepresentation]=[]
        var version:FileVersion?
    }
    static var offers=[URL:Export]()

    static func item(_ output:WorkflowOutput,owner:UUID?,info:Export) throws -> NSPasteboardItem {
        let url=try export(name:output.filename,owner:owner) { try output.writeVerified(to:$0) }
        var info=info
        info.version=FileVersion(output.data)
        offers[url.resolvingSymlinksInPath()]=info
        let item=NSPasteboardItem()
        let mime=info.type ?? CardRepresentation.mime(output.filename)
        let rows=[CardRepresentation(name:output.filename,type:mime,bytes:output.data)] + info.alternatives
        for row in rows {
            if let type=UTType(mimeType:row.type), !type.isDynamic, !type.conforms(to:.url), !type.conforms(to:.plainText) {
                item.setData(row.bytes,forType:.init(type.identifier))
            }
            if row.type=="text/uri-list", let text=String(data:row.bytes,encoding:.utf8),
               let url=URL(string:text), ["http","https"].contains(url.scheme?.lowercased() ?? "") {
                item.setString(text,forType:.URL)
            }
        }
        if let text=rows.first(where:{ $0.type=="text/plain" || $0.type=="text/uri-list" })?.bytes ??
            (output.clipboardFormat == .text ? output.data : nil), let value=String(data:text,encoding:.utf8) {
            item.setString(value,forType:.string)
        }
        if mime.hasPrefix("image/"), !item.types.contains(.png),
           let image=attachmentImage(url,pixels:1600),
           let png=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]) {
            item.setData(png,forType:.png)
        }
        guard item.setString(url.absoluteString,forType:.fileURL) else { throw CocoaError(.fileWriteUnknown) }
        return item
    }
}

extension AppModel {
    func prepareBatch(_ batch:AttachmentBatch) throws -> [AttachmentStore.Input] {
        guard batch.valid(in:self) else { throw PipelineFailure.targetUnavailable }
        return try batch.items.map { item in
            let source=try attachmentURL(item)
            let copy=try AttachmentDrag.export(name:item.name,owner:batch.owner) {
                try FileManager.default.copyItem(at:source,to:$0)
                try item.version?.check($0)
            }
            let single=AttachmentBatch(owner:batch.owner,items:[item])
            AttachmentDrag.offers[copy.resolvingSymlinksInPath()] = .init(batch:single,type:item.contentType,version:item.version)
            return .file(copy)
        }
    }

    func startBatch(_ batch:AttachmentBatch,move:Bool) {
        do {
            let inputs=move ? [] : try prepareBatch(batch)
            beginHandoff(CardHandoff(source:batch.owner,inputs:inputs,batch:batch,moving:move))
        } catch { attachmentIssue=(batch.owner,error.localizedDescription) }
    }

    @discardableResult
    func writeBatch(_ batch:AttachmentBatch,to board:NSPasteboard,cut:Bool=false) -> Bool {
        do {
            guard batch.valid(in:self), !cut || canMoveFiles(batch.owner) else { throw PipelineFailure.targetUnavailable }
            let objects = try batch.items.map { item -> NSPasteboardItem in
                let source=try attachmentURL(item)
                let bytes=try AttachmentStore.fileBytes(source,invalidFile:item.name)
                guard item.version==nil || item.version==FileVersion(bytes) else { throw PipelineFailure.targetUnavailable }
                if item.captured==true && !item.isImage {
                    let text=NSPasteboardItem()
                    guard let value=String(data:bytes,encoding:.utf8),text.setString(value,forType:.string) else { throw CocoaError(.fileReadCorruptFile) }
                    return text
                }
                return try AttachmentDrag.item(WorkflowOutput(filename:item.name,data:bytes),owner:batch.owner,
                                               info:.init(batch:.init(owner:batch.owner,items:[item]),type:item.contentType))
            }
            board.clearContents()
            guard board.writeObjects(objects) else { throw CocoaError(.fileWriteUnknown) }
            cutBatch=cut ? (batch,board.name,board.changeCount) : nil
            if let session=clipboardSession, session.board.name==board.name { session.change=board.changeCount }
            if attachmentIssue?.target == batch.owner { attachmentIssue=nil }
            return true
        } catch { attachmentIssue=(batch.owner,error.localizedDescription); return false }
    }

    // Expand a local multi-selection only for the owner of a live drag.
    // A foreign URL or a plain-text paste can never select other files.
    func resolveTransfer(_ inputs:[AttachmentStore.Input],drop:Bool) throws -> ([AttachmentStore.Input],AttachmentBatch?,Bool) {
        var result=[AttachmentStore.Input](),batch:AttachmentBatch?,local=false
        for input in inputs {
            if case .file(let url)=input, let info=AttachmentDrag.offers[url.resolvingSymlinksInPath()] {
                try info.version?.check(url)
                if let original=info.batch {
                    if drop && !original.valid(in:self) { throw PipelineFailure.targetUnavailable }
                    local = local || original.items.contains { $0.localOnly==true || $0.captured==true }
                    if inputs.count==1 {
                        batch=original
                        if original.items.count>1 { result += try prepareBatch(original); continue }
                    }
                }
                if drop && info.binding?.current()==false { throw PipelineFailure.targetUnavailable }
                if info.type != nil || !info.alternatives.isEmpty {
                    let first=CardRepresentation(name:url.lastPathComponent,type:info.type ?? CardRepresentation.mime(url.lastPathComponent),
                        bytes:try AttachmentStore.fileBytes(url,invalidFile:url.lastPathComponent))
                    result.append(.representations([first]+info.alternatives))
                    continue
                }
            }
            result.append(input)
        }
        return (result,batch,local)
    }
}

extension CardObjects {
    func call(_ source:String,_ args:[String:Any]=[:]) {
        web?.callAsyncJavaScript(source,arguments:args,in:nil,in:Self.world) { _ in }
    }
    // Older markup-only cards have no program state or file importer. A
    // targeted handoff can still edit a normal text field on such a card.
    func placeInEditor(_ inputs:[AttachmentStore.Input],point:[Double],pick:Int) {
        guard let web,let binding=binding(),let model else { return }
        Task {
            do {
                let choices=try inputs.enumerated().map { try $0.element.variants($0.offset) }
                let meta=try CardAppSession.metadata(inputs,choices:choices)
                let reply=try await web.callAsyncJavaScript("""
                    if (!document.elementFromPoint(...point)?.matches('textarea,input')) return null;
                    return await cardObjects.reserve(files,true,point,pick)
                    """,arguments:["files":meta,"point":point,"pick":pick],in:nil,contentWorld:Self.world) as? [String:Any]
                guard binding.current(),let token=reply?["token"] as? Int else { return }
                let types=meta.map { $0["type"] as? String ?? "" }
                let rows=try await CardAppSession.filePayload(inputs,choices:choices,types:types,indices:reply?["indices"] as? [Int] ?? [])
                guard binding.current() else { return }
                let ok=try await web.callAsyncJavaScript("return await cardObjects.importFiles(token,rows)",
                    arguments:["token":token,"rows":rows],in:nil,contentWorld:Self.world) as? Bool
                if ok != true { throw PipelineFailure.targetUnavailable }
            } catch {
                if binding.current() { model.attachmentIssue=(binding.view,error.localizedDescription) }
            }
        }
    }

    func previewDrop(_ point:[CGFloat]?,metadata:[[String:Any]] = []) {
        guard previewPoint != point else { return }
        previewPoint=point
        call("cardObjects.preview(point,files)",["point":point as Any? ?? NSNull(),"files":metadata])
    }
    func freezeDrop(_ point:[CGFloat]?) -> Task<Int?,Never>? {
        previewPoint=nil
        guard let point, let web else { return nil }
        return Task {
            let result=try? await web.callAsyncJavaScript("return cardObjects.freeze(point)",arguments:["point":point],
                                                          in:nil,contentWorld:Self.world)
            return (result as? Int) ?? -1
        }
    }

    func showTransferMenu(_ token:Int,at point:[Double],source:String?,disconnect:String?) {
        guard let web,let model else { return }
        let menu=NSMenu()
        menuToken=token
        func add(_ action:String,_ zh:String,_ en:String) {
            let item=menu.addItem(withTitle:model.userText(zh,en),action:#selector(performTransfer(_:)),keyEquivalent:"")
            item.representedObject=action
            item.target=self
        }
        if disconnect?.isEmpty==false {
            add("disconnect","断开并保留副本","Disconnect and keep copy")
        } else {
            add("copy","复制","Copy")
            add("send","发送到…","Send to…")
            if source?.isEmpty==false { add("link","链接到…","Link to…") }
        }
        #if DEBUG
        if model.isLiveTest { return }
        #endif
        let y=point[1]*web.pageZoom
        menu.popUp(positioning:nil,at:NSPoint(x:point[0]*web.pageZoom,y:web.isFlipped ? y : web.bounds.height-y),in:web)
        menuToken=nil
    }
    @objc private func performTransfer(_ sender:NSMenuItem) {
        guard let token=menuToken, let action=sender.representedObject as? String, binding() != nil else { return }
        call("cardObjects.menuAction(token,action)",["token":token,"action":action])
    }
}

extension AppModel {
    var transferBridges:[CardObjects] {
        projectMounts.allObjects.compactMap { ($0.view as? CardObjectView)?.objects }.filter { $0.binding() != nil }
    }
    func connectTransfers(_ bridge:CardObjects) {
        #if FERRILA_TRACELAB
        traceLab.session?.watchCard(bridge)
        #endif
        guard let binding=bridge.binding() else { return }
        if let pendingTransfer, !pendingTransfer.moving, pendingTransfer.source != binding.view,
           let choices=try? pendingTransfer.inputs.enumerated().map({ try $0.element.variants($0.offset) }),
           let meta=try? CardAppSession.metadata(pendingTransfer.inputs,choices:choices) {
            bridge.call("cardObjects.arm(id,files,link)",["id":pendingTransfer.id.uuidString,"files":meta,"link":pendingTransfer.link != nil])
        }
        if !cardLinks.isEmpty { watchLinks(in:bridge); refreshLinks(in:bridge) }
    }
    func beginHandoff(_ handoff:CardHandoff) {
        endHandoff()
        pendingTransfer=handoff
        for bridge in transferBridges { connectTransfers(bridge) }
        let token=handoff.id
        Task { [weak self] in
            try? await Task.sleep(for:.seconds(60))
            if self?.pendingTransfer?.id==token { self?.endHandoff() }
        }
    }
    func endHandoff() {
        guard pendingTransfer != nil else { return }
        pendingTransfer=nil
        for bridge in transferBridges { bridge.call("cardObjects.arm(null)") }
    }
    func placeHandoff(to target:UUID?,before anchor:UUID?,composer:Bool,in window:NSWindow?) {
        guard let handoff=pendingTransfer, handoff.link==nil else { return }
        defer { endHandoff() }
        guard handoff.binding?.current() != false else { return }
        do {
            if handoff.moving,let target,let batch=handoff.batch {
                try moveBatch(batch,to:target,before:anchor)
            } else {
                _=handleInputDrop(handoff.inputs,to:target,inCard:false,in:window,before:anchor,composer:composer)
            }
        } catch { attachmentIssue=(target,error.localizedDescription) }
    }
    func placeHandoff(_ id:String,binding:CardObjects.Binding,point:[Double],pick:Int,key:String) {
        guard let handoff=pendingTransfer,id==handoff.id.uuidString, !handoff.moving, binding.current(),
              let web=binding.bridge?.web, handoff.source != binding.view else { return }
        defer { endHandoff() }
        guard handoff.binding?.current() != false else { return }
        if let source=handoff.link {
            link(source,to:binding,key:key,pick:pick,point:point)
            return
        }
        if !(web.uiDelegate is CardAppSession) {
            guard let (inputs,_,restricted)=try? resolveTransfer(handoff.inputs,drop:true), !restricted else { return }
            web.objects.placeInEditor(inputs,point:point,pick:pick)
            return
        }
        let y=point[1]*web.pageZoom
        let location=web.convert(CGPoint(x:point[0]*web.pageZoom,y:web.isFlipped ? y : web.bounds.height-y),to:nil)
        _=handleInputDrop(handoff.inputs,to:binding.view,inCard:true,at:location,in:web.window,pick:pick)
    }
}

extension AppModel {
    // Previewing a capsule must not call selectTask: opening a task may
    // refresh a remote source, activate a window or start a conversation.
    func startSpring(_ id:UUID) {
        guard collapsed,draggingTaskID==nil,!taskShelfVisible,!commandPanelVisible,feedback==nil,!pinned,
              !detachedIDs.contains(id), pendingCardTrash[id]==nil,
              let task=sideTasks.first(where:{ $0.id==id && !$0.hidden }), task.acceptsAttachments else { return }
        springJob?.cancel()
        springTarget=(id,selectedTaskID)
        springJob=Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(500)) } catch { return }
            guard let self,self.springTarget?.id==id,self.collapsed,!self.taskShelfVisible,
                  !self.commandPanelVisible,self.sideTasks.contains(where:{$0.id==id && !$0.hidden}),
                  self.work.view(id)?.closed != true else { return }
            self.selectedTaskID=id
            self.reveal(preview:true)
        }
    }
    func finishSpring(_ id:UUID,accept:Bool,inside:Bool=false) {
        guard let target=springTarget,target.id==id else { return }
        springJob?.cancel()
        if inside { return }
        if accept || collapsed {
            if accept && !collapsed { clickExpanded=true }
            springTarget=nil
            return
        }
        springJob=Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(350)) } catch { return }
            guard let self,self.springTarget?.id==id else { return }
            self.springTarget=nil
            guard !self.clickExpanded,!self.pinned,self.selectedTaskID==id,!self.collapsed else { return }
            self.collapse()
            self.selectedTaskID=target.prior
        }
    }
}
