import AppKit
import Combine
import SwiftUI
import WebKit

struct CardTrashRequest: Equatable {
    enum Presentation: Equatable {
        case row
        case attached(pinned: Bool, showingWeb: Bool)
        case floating
    }
    enum Phase: Equatable {
        case arriving
        case undo(until: Date)
        case confirm(interrupts: Bool, until: ContinuousClock.Instant)
        case moving
    }
    let owner: UUID
    let title: String
    let requestID = UUID()
    let requested = Date()
    let presentation: Presentation
    let scope: String
    var phase: Phase = .arriving

    var deadline: Date? {
        if case .undo(let date) = phase { return date }
        return nil
    }
}

struct LibraryItem: Identifiable {
    var builtIn: Bool { InstalledProject.ids.contains(id) }
    let id: UUID
    let title: String
    let symbol: String
    let detail: String
    let updated: Date
    let isOpen: Bool
    let favorite: Bool
    let trashed: Bool
    let imageURL: URL?
}

struct LibraryRecord: Codable {
    var name: String?
    var favorite = false
    var lastUse: Date?
    var location: TaskLocation?
    var hasPreview = false
    var previewDate: Date?

    static let key = "cardLibrary.v1"
    static func load(_ preferences: UserDefaults) -> [UUID: LibraryRecord] {
        preferences.data(forKey: key).flatMap { try? JSONDecoder().decode([UUID: LibraryRecord].self, from: $0) } ?? [:]
    }
}

extension AppModel {
    var libraryItems: [LibraryItem] {
        let live = Dictionary(sideTasks.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let archived = Dictionary(archivedTaskHistory.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let views = work.snapshot.views
        let removed = InstalledProject.removed(in:preferences)
        let ids = Set(live.keys).union(archived.keys).union(views.keys).subtracting(removed)
        var cards = ids.compactMap { id -> LibraryItem? in
            let view = views[id]
            guard view?.resourceOnly != true, work.snapshot.trash?[id] == nil else { return nil }
            let result = view.flatMap { work.artifact($0.selected) }
            let task = live[id] ?? result?.native ?? archived[id]
            guard view != nil || task?.isRetainedCard == true || task?.reading != nil || task?.scratchpad != nil
                  || task?.workFile != nil || (live[id] != nil && task?.terminalLabel == nil) else { return nil }
            let record = libraryMetadata[id]
            let opened = live[id]?.hidden == false && view?.closed != true && view?.hidden != true
            var detail = userText("已关闭", "Closed")
            if opened, let current = live[id] {
                if current.kind == .timer && !current.finished, let value = current.state["remaining"] {
                    detail = current.deadline == nil ? userText("已暂停 ", "Paused ") + value : value
                } else if let activity = taskActivity(current) { detail = activity.label }
                else { detail = current.status.isEmpty ? userText("已打开", "Open") : current.status }
            }
            let name = task?.kind == .timer ? task?.timerSubject : task?.title
            return LibraryItem(id: id, title: record?.name ?? name ?? view?.title ?? userText("卡片", "Card"),
                symbol: task?.symbol ?? "square.grid.2x2", detail: detail,
                updated: record?.lastUse ?? task?.created ?? result?.checked ?? .distantPast,
                isOpen: opened, favorite: record?.favorite == true, trashed: false,
                imageURL: libraryPreviewURL(id))
        }
        cards += trashedTasks.map { entry in
            LibraryItem(id: entry.id, title: libraryMetadata[entry.id]?.name ?? entry.title, symbol: entry.symbol,
                detail: entry.date.formatted(date: .abbreviated, time: .shortened), updated: entry.date,
                isOpen: false, favorite: false, trashed: true, imageURL: libraryPreviewURL(entry.id))
        }
        let represented = Set(cards.map(\.id))
        for project in InstalledProject.available(in:preferences) where !represented.contains(project.id) {
            let record = libraryMetadata[project.id]
            cards.append(LibraryItem(id: project.id, title: record?.name ?? project.title,
                symbol: project.symbol, detail: "", updated: record?.lastUse ?? .distantPast,
                isOpen: false, favorite: record?.favorite == true, trashed: false, imageURL: nil))
        }
        return cards
    }

    func libraryQuickTask(_ id: UUID) -> SideTask? {
        guard work.view(id)?.closed != true else { return nil }
        return sideTasks.first { $0.id == id && !$0.hidden }
    }

    private func saveLibraryMetadata() {
        if let data = try? JSONEncoder().encode(libraryMetadata) {
            preferences.set(data, forKey: LibraryRecord.key)
        }
        objectWillChange.send()
    }

    func libraryUsed(_ id: UUID) {
        if let last = libraryMetadata[id]?.lastUse, Date().timeIntervalSince(last) < 1 { return }
        libraryMetadata[id, default: LibraryRecord()].lastUse = Date()
        saveLibraryMetadata()
    }

    func libraryHasOriginal(_ id: UUID) -> Bool {
        guard let task = libraryQuickTask(id) else { return false }
        return task.kind == .web || task.workFile != nil || task.reading?.references?.first != nil ||
            (task.taskSurface?.apiData?.recordPagePointer != nil && task.liveValues?["recordPageURL"] != nil)
    }

    func isFavoriteCard(_ id: UUID) -> Bool { libraryMetadata[id]?.favorite == true }

    var favoriteProtectionLabel: String { userText("收藏保护中", "Protected by Favorites") }

    var favoriteProtectionHint: String {
        userText("已收藏，取消收藏后可删除", "Protected by Favorites. Remove from Favorites to delete.")
    }

    var builtInRemovalWarning: String {
        userText("预制卡片不会进入回收站。只有重置应用才能恢复默认卡片。", "Built-in cards skip Trash. Only Reset App restores their defaults.")
    }

    func favoriteActionLabel(removing: Bool) -> String {
        removing ? userText("取消收藏", "Remove from Favorites") : userText("收藏", "Add to Favorites")
    }

    func favoriteActionHint(removing: Bool) -> String {
        removing ? userText("取消收藏并解除保护", "Remove from Favorites and unlock")
                 : userText("收藏并防止误删", "Add to Favorites and protect from deletion")
    }

    // A mixed selection stays intact. Check again after asynchronous work, before saving.
    func permitsCardDeletion(_ ids: Set<UUID>) -> Bool {
        !ids.contains(where: isFavoriteCard)
    }

    func trashReview(_ ids:Set<UUID>) -> OperationReview {
        func interrupts(_ id:UUID) -> Bool {
            if runOwning(id) != nil || work.view(id)?.artifacts.contains(where:{
                workJobs[$0] != nil || journalQueue[$0] != nil
            }) == true { return true }
            if pendingRoutingRequests.contains(where:{ $0.taskID == id }) || queuedTaskRequests.contains(where:{ $0.taskID == id }) { return true }
            guard let task = sideTasks.first(where:{ $0.id == id }) else { return false }
            switch taskActivity(task) {
            case .working, .queued: return true
            default: return task.playing || task.kind == .timer && !task.finished && task.deadline != nil
            }
        }
        let running = ids.filter(interrupts)
        let permanent = !ids.isDisjoint(with:InstalledProject.ids)
        let versions = ids.map { id in
            let items = work.view(id)?.artifacts.map { "\($0)/\(work.artifact($0)?.revision ?? -1)" } ?? []
            return "\(id)/\(running.contains(id))/" + items.joined(separator:",")
        }.sorted()
        return OperationReview("Cards",impact:permanent || !running.isEmpty ? .sensitive : .boundLocal,
            target:ids.map(\.uuidString).sorted().joined(separator:","),operation:permanent ? "delete" : "trash",
            version:versions.joined(separator:";") + (preferences.string(forKey:OperationReview.epochKey) ?? ""))
    }

    func trashWarning(_ ids:Set<UUID>) -> String {
        if !ids.isDisjoint(with:InstalledProject.ids) { return builtInRemovalWarning }
        if trashReview(ids).impact == .sensitive {
            return userText("进行中的操作将停止。卡片可从回收站恢复。","Any work in progress will stop. You can restore the cards from Trash.")
        }
        return userText("卡片可从回收站恢复。","You can restore the cards from Trash.")
    }

    // Agent commands can include closed and multiple cards. Direct controls
    // review their single bound target in the row that received the gesture.
    func authorizeTrash(_ ids:Set<UUID>, scope:String) async throws {
        let review = trashReview(ids)
        guard permitsCardDeletion(ids), review.scope == scope, ids.isDisjoint(with:InstalledProject.ids) else { throw CancellationError() }
        if review.policy(preferences) == .direct { return }
        try await review.authorize(self,alert:{
            let dialog = NSAlert()
            dialog.messageText = self.userText("移入回收站？","Move to Trash?")
            let names = self.libraryItems.filter { ids.contains($0.id) }.map(\.title).joined(separator:", ")
            dialog.informativeText = names + "\n" + self.trashWarning(ids)
            dialog.addButton(withTitle:self.userText("取消","Cancel"))
            dialog.addButton(withTitle:self.userText("移入回收站","Move to Trash"))
            return dialog
        },current:{ self.permitsCardDeletion(ids) && self.trashReview(ids).scope == scope })
    }

    func favoriteLibraryCards(_ ids: Set<UUID>, _ value: Bool) {
        for item in libraryItems where ids.contains(item.id) && !item.trashed {
            libraryMetadata[item.id, default: LibraryRecord()].favorite = value
        }
        saveLibraryMetadata()
        if value {
            for (id, countdown) in pendingCardTrash where ids.contains(countdown.owner) && isFavoriteCard(countdown.owner) {
                restorePendingCard(id, countdown: countdown)
            }
        }
    }

    func promptLibraryRename(_ id: UUID) {
        guard let item = libraryItems.first(where: { $0.id == id && !$0.trashed }) else { return }
        let alert = NSAlert()
        alert.messageText = userText("重命名卡片", "Rename Card")
        let field = NSTextField(string: item.title)
        field.frame.size = NSSize(width: 270, height: 24)
        alert.addButton(withTitle: userText("保存", "Save"))
        alert.addButton(withTitle: userText("取消", "Cancel"))
        let original = item.title
        Task { [weak self, operationPrompts] in
            guard let value = await operationPrompts.edit(.name(id), alert: alert, field: field),
                  let self, let current = libraryItems.first(where: { $0.id == id && !$0.trashed }) else { return }
            guard current.title == original else {
                lastActionError = userText("名称已变更，请重新打开。", "The name changed. Open Rename again.")
                return
            }
            renameLibraryCard(id, to: value)
        }
    }

    func renameLibraryCard(_ id: UUID, to title: String) {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 240, libraryItems.contains(where: { $0.id == id && !$0.trashed }) else {
            lastActionError = userText("请输入 1 至 240 个字符的名称。", "Use a name of 1 to 240 characters.")
            return
        }
        libraryMetadata[id, default: LibraryRecord()].name = value
        saveLibraryMetadata()
        if let i = sideTasks.firstIndex(where: { $0.id == id }) { sideTasks[i].title = value }
        if let i = archivedTaskHistory.firstIndex(where: { $0.id == id }) {
            archivedTaskHistory[i].title = value
            persistTaskHistory()
        }
        floatingWindows.panel(for: id)?.title = value
        commitTaskChanges()
    }

    func rememberLibraryCard(_ id: UUID) {
        captureLibraryPreview(id)
        libraryMetadata[id, default: LibraryRecord()].location = windowOwner(for: id) != nil ? .window
            : (!collapsed && selectedTaskID == id ? .attached : .capsule)
        saveLibraryMetadata()
    }

    func foldLibraryCard(_ id: UUID) {
        if let owner = windowOwner(for: id) {
            captureLibraryPreview(owner)
            returnToCapsule(owner)
        } else if selectedTaskID == id { collapse() }
    }

    @discardableResult
    func openLibraryCard(_ id: UUID, at point: NSPoint? = nil, inCapsule: Bool = false) -> TaskLocation? {
        guard !InstalledProject.removed(in:preferences).contains(id), work.snapshot.trash?[id] == nil, work.view(id)?.resourceOnly != true else { return nil }
        if runOwning(id)?.context?.placeholderID == id { openTaskConversation(id); return nil }
        if work.view(id) == nil, let project = InstalledProject.catalog.first(where: { $0.id == id }) {
            do {
                var surface = try project.make()
                surface.title = libraryMetadata[id]?.name ?? surface.title
                _ = try RequestRun.$current.withValue(RequestRun(model: self)) {
                    try commitTaskSurface(surface, id: id, ticket: nil)
                }
            } catch {
                lastActionError = error.localizedDescription
                return nil
            }
        }
        let alreadyOpen = libraryQuickTask(id) != nil
        if !alreadyOpen {
            guard restoreHistoryTask(id, showCard: false) else {
                lastActionError = userText("无法打开这张卡片。", "This card could not be opened.")
                return nil
            }
        }
        libraryUsed(id)
        if inCapsule {
            foldLibraryCard(id)
            onShow?()
            return .capsule
        } else if point != nil || (!alreadyOpen && libraryMetadata[id]?.location == .window) {
            openIndependent(id, at: point, groupTimers: false)
            return windowOwner(for:id) == nil ? nil : .window
        } else if !alreadyOpen && libraryMetadata[id]?.location == .capsule {
            onShow?()
            return .capsule
        } else {
            guard selectTask(id, expanded: true) else { return nil }
            return windowOwner(for:id) == nil ? .attached : .window
        }
    }

    func libraryDrop(_ ids: Set<UUID>, at point: NSPoint) {
        let capsule = capsuleFrame.contains(point)
        if !capsule && !isLiveTest {
            guard NSScreen.screens.contains(where: { $0.visibleFrame.contains(point) }) else { return }
            let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
            if number > 0, let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[String: Any]],
               let layer = info.first?[kCGWindowLayer as String] as? Int, layer >= 0 { return }
        }
        for (index, id) in ids.enumerated() {
            let offset = CGFloat(index % 10) * 22
            openLibraryCard(id, at: NSPoint(x: point.x + offset, y: point.y - offset), inCapsule: capsule)
        }
    }

    func closeLibraryCard(_ id: UUID) { closeTask(id) }

    func scheduleCardTrash(_ id: UUID, owner: UUID) {
        guard !InstalledProject.ids.contains(owner), pendingCardTrash[id] == nil, capsuleOwner(id) == owner,
              permitsCardDeletion([owner]), let target = listedTasks.first(where: { $0.id == owner && !$0.hidden })
        else { return }
        let presentation: CardTrashRequest.Presentation
        if detachedIDs.contains(id), floatingWindows.panel(for: id)?.isVisible == true {
            presentation = .floating
        } else if !collapsed && !taskShelfVisible && selectedSideTask?.id == id {
            presentation = .attached(pinned: pinned, showingWeb: webExpanded)
        } else if ambientTasks.contains(where: { $0.id == id }) || (taskShelfVisible && quickTasks.contains(where: { $0.id == id })) {
            presentation = .row
        } else { return }
        let title = libraryMetadata[owner]?.name ?? (target.kind == .timer ? target.timerSubject : target.title)
        let request = CardTrashRequest(owner: owner, title: title, presentation: presentation, scope: trashReview([owner]).scope)
        pendingCardTrash[id] = request
        let arrived: () -> Void = { [weak self] in
            self?.presentTrashRequest(id, request)
        }
        switch presentation {
        case .floating:
            onShow?()
            onResize?(windowSize)
            floatingWindows.foldForTrash(id, completion: arrived)
        case .attached:
            collapse(keepingSource: true)
            if shellLayout.edge == nil || motionReduced {
                arrived()
            } else {
                Task {
                    try? await Task.sleep(for: .seconds(CalmMotion.collapse))
                    arrived()
                }
            }
        case .row: arrived()
        }
    }

    private func presentTrashRequest(_ id: UUID, _ request: CardTrashRequest) {
        guard pendingCardTrash[id] == request else { return }
        let review = trashReview([request.owner])
        guard review.scope == request.scope else { restorePendingCard(id, countdown: request); return }
        var active = request
        let delay: Duration
        if review.policy(preferences) == .direct {
            delay = .seconds(3)
            active.phase = .undo(until: Date().addingTimeInterval(3))
        } else {
            // Consent is explicit. Time passing can only cancel this request.
            delay = .seconds(90)
            active.phase = .confirm(interrupts: review.impact == .sensitive, until: .now + delay)
        }
        pendingCardTrash[id] = active
        Task { [weak self, active] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, pendingCardTrash[id] == active else { return }
            if case .undo = active.phase {
                await commitCardTrash(id, request: active)
            } else {
                restorePendingCard(id, countdown: active)
            }
        }
    }

    func confirmCardTrash(_ id: UUID, request: CardTrashRequest) {
        guard case .confirm = request.phase, pendingCardTrash[id] == request else { return }
        Task { [weak self] in
            await self?.commitCardTrash(id, request: request)
        }
    }

    private func commitCardTrash(_ id: UUID, request: CardTrashRequest) async {
        guard pendingCardTrash[id] == request else { return }
        let owner = request.owner
        let review = trashReview([owner])
        let approved: Bool
        switch request.phase {
        case .undo: approved = review.policy(preferences) == .direct
        case .confirm(_, let until): approved = ContinuousClock.now < until
        case .arriving, .moving: return
        }
        guard approved, !Task.isCancelled, capsuleOwner(id) == owner, permitsCardDeletion([owner]),
              listedTasks.contains(where: { $0.id == owner && !$0.hidden }), review.scope == request.scope
        else { restorePendingCard(id, countdown: request); return }
        // Consume the exact request before stopping work or suspending.
        var moving = request
        moving.phase = .moving
        pendingCardTrash[id] = moving
        if await trashLibraryCards([owner], offerUndo: false).contains(owner) {
            if pendingCardTrash[id] == moving { pendingCardTrash[id] = nil }
            onResize?(windowSize)
        } else {
            restorePendingCard(id, countdown: moving)
        }
    }

    func undoCardTrash(_ id: UUID, countdown: CardTrashRequest) {
        // A visible cancel control may be from the frame before the row arrived.
        guard let current = pendingCardTrash[id], current.requestID == countdown.requestID,
              current.phase != .moving else { return }
        restorePendingCard(id, countdown: current)
    }

    private func restorePendingCard(_ id: UUID, countdown: CardTrashRequest) {
        guard pendingCardTrash[id] == countdown else { return }
        pendingCardTrash[id] = nil
        switch countdown.presentation {
        case .floating:
            floatingWindows.restoreAfterTrash(id)
            onResize?(windowSize)
        case .attached(let wasPinned, let wasShowingWeb):
            guard collapsed, !taskShelfVisible, selectedSideTask?.id == id else { return }
            pinned = wasPinned
            webExpanded = wasShowingWeb
            clickExpanded = true
            collapsed = false
            onResize?(windowSize)
        case .row: break
        }
    }

    @discardableResult
    func trashLibraryCards(_ ids: Set<UUID>, offerUndo: Bool = true) async -> Set<UUID> {
        let selected = Set(libraryItems.filter { ids.contains($0.id) && !$0.trashed }.map(\.id))
        guard permitsCardDeletion(selected) else { return [] }
        let installed = selected.intersection(InstalledProject.ids)
        if !installed.isEmpty {
            guard installed.allSatisfy({ runOwning($0) == nil && work.view($0)?.artifacts.allSatisfy {
                workJobs[$0] == nil && journalQueue[$0] == nil
            } != false }) else {
                lastActionError = "Wait for the current operation to finish before deleting this card."
                return []
            }
            let previous = InstalledProject.removed(in:preferences)
            preferences.set(previous.union(installed).map(\.uuidString),forKey:InstalledProject.removalKey)
            finishHistoryDeletion(installed)
            if installed.contains(where: { work.view($0) != nil }) {
                preferences.set(previous.map(\.uuidString),forKey:InstalledProject.removalKey)
                return []
            }
            for id in installed { forgetLibraryCard(id) }
            objectWillChange.send()
        }
        let moved = await moveCardsToTrash(selected.subtracting(installed),offerUndo:offerUndo)
        return moved.union(installed)
    }

    @discardableResult
    func moveCardsToTrash(_ requested:Set<UUID>, offerUndo:Bool = true) async -> Set<UUID> {
        guard !requested.isEmpty, permitsCardDeletion(requested), requested.isDisjoint(with:InstalledProject.ids) else { return [] }
        for id in requested where libraryQuickTask(id) != nil { rememberLibraryCard(id) }
        await deleteHistoryTasks(requested)
        let deleted = requested.filter { work.snapshot.trash?[$0] != nil }
        if offerUndo && !deleted.isEmpty {
            libraryDeletion = Array(deleted)
            if cardLibraryWindow?.isVisible != true && !isLiveTest && preferences === UserDefaults.standard {
                showLibraryUndo(deleted)
            }
        }
        return deleted
    }

    func restoreLibraryCards(_ ids: Set<UUID>) {
        for id in ids { restoreFromTrash(id, openConversation: false) }
        objectWillChange.send()
    }

    func forgetLibraryCard(_ id: UUID) {
        measuredProjects[id] = nil
        if attachedCardSizes.removeValue(forKey: id) != nil { AttachedCardSize.save(attachedCardSizes, in: preferences) }
        if edgeCardChoices.removeValue(forKey: id.uuidString) != nil {
            preferences.set(edgeCardChoices, forKey: "capsule.edgeCards")
        }
        if let url = libraryPreviewURL(id) { try? FileManager.default.removeItem(at: url) }
        libraryMetadata[id] = nil
        saveLibraryMetadata()
    }

    private func libraryPreviewURL(_ id: UUID) -> URL? {
        libraryMetadata[id]?.hasPreview == true ? libraryPreviewRoot.appendingPathComponent(id.uuidString + ".jpg") : nil
    }

    func captureVisibleLibraryPreviews() {
        for id in Set(presentedProjects.allObjects.compactMap(\.taskID)) { captureLibraryPreview(id) }
    }

    func captureLibraryPreview(_ id: UUID) {
        guard let marker = presentedProjects.allObjects.first(where: { $0.taskID == id && $0.window != nil }),
              let window = marker.window, window.isVisible, let host = window.contentView,
              !marker.isHiddenOrHasHiddenAncestor, !marker.visibleRect.isEmpty,
              !showingWeb || selectedTaskID != id, handoffSource?.taskID != id,
              libraryQuickTask(id)?.opensSourceByDefault != true else { return }
        if let mount = projectMounts.allObjects.first(where: { $0.id == id && $0.view?.window === window && $0.ready() }),
           let web = mount.view as? WKWebView, web.bounds.width > 50, web.bounds.height > 40 {
            captureLibraryDocument(web, id: id)
            return
        }
        guard libraryQuickTask(id)?.taskSurface == nil, libraryQuickTask(id)?.kind != .timer else { return }
        let rect = host.convert(marker.visibleRect, from: marker).intersection(host.bounds).integral
        guard rect.width > 50, rect.height > 40, rect.width * rect.height < 8_000_000,
              let bitmap = host.bitmapImageRepForCachingDisplay(in: rect) else { return }
        host.cacheDisplay(in: rect, to: bitmap)
        guard let image = bitmap.cgImage else { return }
        storeLibraryImage(image, id: id)
    }

    func captureLibraryDocument(_ web: WKWebView, id: UUID) {
        let started = Date()
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 410
        var rect = web.bounds
        rect.size.height = min(rect.height, rect.width * 0.8)
        config.rect = rect
        web.takeSnapshot(with: config) { [weak self] snapshot, _ in
            guard let self, self.libraryMetadata[id]?.previewDate ?? .distantPast < started,
                  self.work.view(id) != nil || self.work.snapshot.trash?[id] != nil || self.libraryQuickTask(id) != nil,
                  let image = snapshot?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            self.storeLibraryImage(image, id: id)
        }
    }

    private func storeLibraryImage(_ image: CGImage, id: UUID) {
        let ratio = min(1, 900 / CGFloat(max(image.width, image.height)))
        guard let ctx = CGContext(data: nil, width: Int(CGFloat(image.width) * ratio), height: Int(CGFloat(image.height) * ratio),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        let bounds = CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height)
        ctx.setFillColor(NSColor.windowBackgroundColor.cgColor)
        ctx.fill(bounds)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: bounds)
        guard let scaled = ctx.makeImage(), let data = NSBitmapImageRep(cgImage: scaled)
            .representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return }
        do {
            try FileManager.default.createDirectory(at: libraryPreviewRoot, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: libraryPreviewRoot.appendingPathComponent(id.uuidString + ".jpg"), options: .atomic)
            libraryMetadata[id, default: LibraryRecord()].hasPreview = true
            libraryMetadata[id]?.previewDate = Date()
            saveLibraryMetadata()
        } catch { Diagnostics.record("library_preview_failed", ["taskID": id.uuidString]) }
    }
}

extension AppModel {
    private func showLibraryUndo(_ ids: Set<UUID>) {
        libraryUndoPanel?.orderOut(nil)
        let stamps = ids.compactMap { work.snapshot.trash?[$0] }.map { ($0.id, $0.date) }
        let bounds = NSScreen.screens.first { $0.frame.intersects(capsuleFrame) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? capsuleFrame
        let size = NSSize(width: 76, height: 22)
        let gap: CGFloat = 5
        let below = capsuleFrame.minY - size.height - gap
        let frame = NSRect(x: min(bounds.maxX - size.width, max(bounds.minX, capsuleFrame.midX - size.width / 2)),
                           y: below >= bounds.minY ? below : capsuleFrame.maxY + gap,
                           width: size.width, height: size.height)
        let panel = makeTrashUndoPanel(frame: frame, deadline: Date().addingTimeInterval(3), identifier: "capsule-trash-undo") { [weak self] panel in
            guard let self, panel === self.libraryUndoPanel else { return }
            self.restoreLibraryCards(Set(stamps.compactMap { self.work.snapshot.trash?[$0.0]?.date == $0.1 ? $0.0 : nil }))
            panel.orderOut(nil)
            self.libraryUndoPanel = nil
        }
        libraryUndoPanel = panel
        panel.orderFrontRegardless()
        Task { [weak self, weak panel] in
            try? await Task.sleep(for: .seconds(3))
            guard let panel, self?.libraryUndoPanel === panel else { return }
            panel.orderOut(nil)
            self?.libraryUndoPanel = nil
        }
    }

    func makeTrashUndoPanel(frame: NSRect, deadline: Date, identifier: String, undo: @escaping (NSPanel) -> Void) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        let button = Button { [weak panel] in
            if let panel { undo(panel) }
        } label: {
            TrashUndoLabel(undo: userText("撤销", "Undo"), deadline: deadline)
                .frame(width: frame.width, height: frame.height)
                .background(.regularMaterial, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(userText("撤销移入回收站", "Undo Move to Trash"))
        .accessibilityIdentifier(identifier)
        .preferredColorScheme(settings.appearance.scheme)
        panel.contentView = NSHostingView(rootView: button)
        return panel
    }
}
