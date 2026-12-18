import AppKit

struct AttachmentBatch: Equatable {
    let owner: UUID
    let items: [LocalAttachment]
    func valid(in model:AppModel) -> Bool {
        !items.isEmpty && model.attachments(for:owner,includingHistory:true).filter { items.contains($0) } == items
    }
}

// Keep undo material out of the manifest. Only a file actually being
// removed needs a private temporary copy. A move never copies file bytes.
@MainActor
final class AttachmentEdit {
    let owners:Set<UUID>
    let before,after:AttachmentStore.Index
    private var saved:[UUID:URL] = [:]

    init(_ old:AttachmentStore.Index,_ new:AttachmentStore.Index,owners:Set<UUID>) {
        self.owners=owners
        before=old.filter { owners.contains($0.key) }
        after=new.filter { owners.contains($0.key) }
    }

    func apply(to model:AppModel,forward:Bool) throws {
        let from = forward ? before : after, to = forward ? after : before
        let store = model.attachmentStore
        let current = model.attachmentDrafts
        guard owners.allSatisfy({ model.work.snapshot.trash?[$0] == nil && model.work.view($0)?.closed != true }),
              current.filter({ owners.contains($0.key) }) == from else { throw PipelineFailure.targetUnavailable }
        var next=current.filter { !owners.contains($0.key) }
        let otherIDs = Set(next.values.joined().map(\.id))
        let old = from.values.flatMap { $0 }, new = to.values.flatMap { $0 }
        let oldIDs = Set(old.map(\.id)), newIDs = Set(new.map(\.id))
        guard newIDs.isDisjoint(with:otherIDs), oldIDs.isDisjoint(with:otherIDs),
              newIDs.count == new.count else { throw PipelineFailure.targetUnavailable }
        for (key,list) in to { next[key]=list }
        let removed = old.filter { !newIDs.contains($0.id) }
        for item in removed {
            let source = try store.url(item)
            try item.version?.check(source)
            if saved[item.id] == nil {
                saved[item.id] = try AttachmentDrag.stage(name:item.name) { try FileManager.default.copyItem(at:source,to:$0) }
            }
        }
        var restored = [LocalAttachment]()
        do {
            for item in new where !oldIDs.contains(item.id) {
                if let copy=saved[item.id] {
                    try FileManager.default.copyItem(at:copy,to:store.location(item))
                    restored.append(item)
                }
                try item.version?.check(store.url(item))
            }
            try model.commitAttachments(next)
        } catch {
            for item in restored { store.discard(item) }
            throw error
        }
        for item in removed { store.discard(item) }
    }

    deinit {
        for file in saved.values { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
    }
}

extension AppModel {
    func commitTransfer(_ next:AttachmentStore.Index,owners:Set<UUID>) throws {
        guard attachmentDrafts != next else { return }
        let edit = AttachmentEdit(attachmentDrafts,next,owners:owners)
        try edit.apply(to:self,forward:true)
        attachmentUndo.append(edit)
        if attachmentUndo.count>24 { attachmentUndo.removeFirst() }
        attachmentRedo.removeAll()
        attachmentSelection=nil
    }

    @discardableResult
    func undoTransfer(_ owner:UUID,redo:Bool=false) -> Bool {
        let stack = redo ? attachmentRedo : attachmentUndo
        guard let i=stack.lastIndex(where:{ $0.owners.contains(owner) }) else { return false }
        let edit=stack[i]
        do {
            try edit.apply(to:self,forward:redo)
            if redo { attachmentUndo.append(attachmentRedo.remove(at:i)) }
            else { attachmentRedo.append(attachmentUndo.remove(at:i)) }
            attachmentSelection=nil
            attachmentIssue=nil
        } catch {
            attachmentIssue=(owner,userText("附件已改变，未覆盖当前内容。","Attachments changed. Current items were kept."))
        }
        return true
    }

    func selectAttachment(_ item:LocalAttachment,owner:UUID,extend:Bool) {
        let all=attachments(for:owner)
        var ids = attachmentSelection?.owner==owner ? attachmentSelection?.items.map(\.id) ?? [] : []
        if extend, let start=all.firstIndex(where:{ $0.id==ids.first }), let end=all.firstIndex(of:item) {
            ids=all[min(start,end)...max(start,end)].map(\.id)
        } else if ids.contains(item.id) { ids.removeAll { $0==item.id } }
        else { ids.append(item.id) }
        attachmentSelection=ids.isEmpty ? nil : AttachmentBatch(owner:owner,items:all.filter { ids.contains($0.id) })
    }

    func attachmentBatch(_ item:LocalAttachment,from owner:UUID) -> AttachmentBatch {
        if let selection=attachmentSelection, selection.owner==owner, selection.items.contains(item), selection.valid(in:self) { return selection }
        return AttachmentBatch(owner:owner,items:[item])
    }

    func moveBatch(_ batch:AttachmentBatch,to owner:UUID,before anchor:UUID?=nil) throws {
        guard batch.valid(in:self), batch.items.allSatisfy({ $0.captured != true }),
              work.snapshot.trash?[owner] == nil, work.view(owner)?.closed != true,
              batch.owner == owner || (canMoveFiles(batch.owner) && canMoveFiles(owner)) else { throw PipelineFailure.targetUnavailable }
        for item in batch.items {
            let url=try attachmentURL(item)
            try item.version?.check(url)
        }
        var next=attachmentDrafts
        next[batch.owner]?.removeAll { batch.items.contains($0) }
        if next[batch.owner]?.isEmpty==true { next[batch.owner]=nil }
        var target=next[owner] ?? []
        let index=target.firstIndex { $0.id==anchor }
        if anchor != nil && index == nil {
            if batch.owner==owner && batch.items.contains(where:{ $0.id==anchor }) { return }
            throw PipelineFailure.targetUnavailable
        }
        target.insert(contentsOf:batch.items,at:index ?? target.count)
        next[owner]=target
        try commitTransfer(next,owners:[batch.owner,owner])
        attachmentIssue=nil
    }

    func canMoveFiles(_ owner:UUID) -> Bool {
        guard let task=sideTasks.first(where:{ $0.id==owner && !$0.hidden }), task.clipboardOrder==nil,
              task.attachmentCollection==true || task.taskSurface?.fileView != nil,
              work.view(owner)?.closed != true, work.snapshot.trash?[owner]==nil else { return false }
        return true
    }

    func removeSelection(_ batch:AttachmentBatch) {
        guard batch.valid(in:self), canMoveFiles(batch.owner) else { return }
        var next=attachmentDrafts
        next[batch.owner]?.removeAll { batch.items.contains($0) }
        if next[batch.owner]?.isEmpty==true { next[batch.owner]=nil }
        do { try commitTransfer(next,owners:[batch.owner]) }
        catch { attachmentIssue=(batch.owner,error.localizedDescription) }
    }
}
