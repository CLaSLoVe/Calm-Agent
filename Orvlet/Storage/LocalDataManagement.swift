import Foundation
import WebKit

struct MemoryListItem: Identifiable {
    enum Kind { case task, site, card(CardPresentationRule) }
    let id: String
    let kind: Kind
    let title: String
    let detail: String
    let updated: Date?
}

enum LocalDataKind: String, CaseIterable, Identifiable {
    case interfaces, web, pages, conversations
    var id: String { rawValue }
    var title: String {
        switch self {
        case .interfaces: "Saved interfaces"
        case .web: "Web cache"
        case .pages: "Recent pages"
        case .conversations: "Chat messages"
        }
    }
    var chineseTitle: String {
        switch self {
        case .interfaces: "已存卡片样式"
        case .web: "网页缓存"
        case .pages: "最近页面"
        case .conversations: "聊天记录"
        }
    }
    var chineseDetail: String {
        switch self {
        case .interfaces: "保存的设计和显示偏好"
        case .web: "网页临时资源"
        case .pages: "访问记录、继续浏览的位置和网站记忆"
        case .conversations: "对话、草稿和任务记忆"
        }
    }
    var chineseConfirmation: String {
        switch self {
        case .interfaces: "清除已存设计和显示偏好。内置预设及当前任务会保留。"
        case .web: "清除网页临时资源。保留登录、工具和对话。"
        case .pages: "清除访问记录、继续浏览的位置和网站记忆。"
        case .conversations: "清除全部对话（含回收站）、草稿及其衍生记忆。任务卡片会保留。此操作无法撤销。"
        }
    }
    var symbol: String {
        switch self {
        case .interfaces: "square.grid.2x2"
        case .web: "globe"
        case .pages: "clock.arrow.circlepath"
        case .conversations: "bubble.left.and.bubble.right"
        }
    }
    var detail: String {
        switch self {
        case .interfaces: "Saved designs and card preferences"
        case .web: "Temporary page resources"
        case .pages: "Visited pages, resume points and website experience"
        case .conversations: "Saved messages, drafts and task memory"
        }
    }
    var confirmation: String {
        switch self {
        case .interfaces:
            "Remove saved designs and card preferences? Built-in presets remain available. Open tasks stay as they are."
        case .web:
            "Remove cached page resources? Sign-ins, saved tools and conversations stay. Pages may reload resources next time."
        case .pages: "Remove recent-page history, saved resume points and website experience?"
        case .conversations:
            "Remove all messages (including Trash), drafts, task memory and website experience from these conversations? This cannot be undone."
        }
    }
}

enum LocalDataSize {
    static func label(_ bytes: Int) -> String {
        bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
    nonisolated static func webCacheBytes() -> Int? {
        guard let bundle = Bundle.main.bundleIdentifier else { return nil }
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let roots = [
            caches.appendingPathComponent("WebKit/NetworkCache"),
            caches.appendingPathComponent(bundle + "/WebKit/NetworkCache"),
            library.appendingPathComponent("WebKit/WebsiteData/NetworkCache"),
            library.appendingPathComponent("WebKit/" + bundle + "/WebsiteData/NetworkCache"),
        ]
        var total = 0
        var found = false
        var failed = false
        for root in roots where fm.fileExists(atPath: root.path) {
            found = true
            guard
                let files = fm.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileAllocatedSizeKey],
                    options: [.skipsPackageDescendants],
                    errorHandler: { _, _ in
                        failed = true
                        return false
                    })
            else { return nil }
            for case let file as URL in files {
                guard
                    let values = try? file.resourceValues(forKeys: [
                        .isRegularFileKey, .isSymbolicLinkKey, .fileAllocatedSizeKey,
                    ])
                else { return nil }
                if values.isSymbolicLink == true {
                    files.skipDescendants()
                    continue
                }
                if values.isRegularFile == true { total += values.fileAllocatedSize ?? 0 }
            }
        }
        return !failed && (found || fm.isReadableFile(atPath: caches.path)) ? total : nil
    }
}

extension AppModel {
    var canClearChatMessages: Bool {
        !busy && queuedTaskRequests.isEmpty && globalRoutingTask == nil && !buildingSurface && interfaceJobs.isEmpty
            && taskActionJobs.isEmpty
    }
    var canClearLocalData: Bool { canClearChatMessages && !exportingContent }
    func storedBytes(for kind: LocalDataKind) -> Int {
        switch kind {
        case .interfaces:
            (adaptive.cache.defaults.data(forKey: "surfaces.v1")?.count ?? 0) + interfaceMemory.storedBytes
        case .pages: (preferences.data(forKey: "history")?.count ?? 0) + sessions.storedBytes + memoryDB.bytes(scope: "site")
        case .conversations:
            (preferences.data(forKey: "conversation.v1")?.count ?? 0) + memoryDB.bytes(scope: "task")
                + trashedTasks.reduce(0) { $0 + ($1.messages.isEmpty ? 0 : (try? JSONEncoder().encode($1.messages).count) ?? 0) }
        case .web: 0
        }
    }
    @discardableResult func clearChatMessages(taskID: UUID? = nil) -> Bool {
        guard canClearChatMessages else { return false }
        do { try work.clearTrashedMessages(taskID) }
        catch { lastActionError = error.localizedDescription; return false }
        let receipts = Set(messages.filter { $0.pendingReminder != nil && (taskID == nil || $0.taskID == taskID) }.map(\.id))
        removeReminders { receipts.contains($0.id) }
        let cleared = eraseConversationData(taskID)
        onCommandResize?(commandWindowHeight)
        return cleared
    }

    // History clears only the confirmed transcripts. Keep unsent drafts, live cards and Trash intact.
    func clearHistoryChats(_ selection: [UUID: Set<UUID>]) {
        guard canClearChatMessages else { return }
        let current = historyChatSelection
        let confirmed = selection.filter { current[$0.key] == $0.value }
        guard !confirmed.isEmpty else { return }
        let keys = confirmed.keys.map(\.uuidString)
        let removed = Set(confirmed.values.joined())
        setClearPhase(true, for: keys)
        removeReminders { removed.contains($0.id) }
        for (id, ids) in confirmed {
            invalidateConversation(id, removed: ids, keepDrafts: true)
        }
        messages.removeAll { removed.contains($0.id) }
        persistClearedConversation()
        setClearPhase(false, for: keys)
        var cleared = [String]()
        for id in confirmed.keys {
            if clearConversationMemory(id) { cleared.append(id.uuidString) }
        }
        setClearPhase(nil, for: cleared)
        onCommandResize?(commandWindowHeight)
    }

    private var pendingConversationClears: [String: Bool] {
        preferences.dictionary(forKey: "pendingConversationClear.v1") as? [String: Bool] ?? [:]
    }

    func hasPendingMemoryClear(_ taskID: UUID) -> Bool {
        let journal = pendingConversationClears
        return journal["all"] != nil || journal[taskID.uuidString] != nil
    }

    private func setClearPhase(_ phase: Bool?, for keys: [String]) {
        var journal = pendingConversationClears
        for key in keys { journal[key] = phase }
        if journal.isEmpty { preferences.removeObject(forKey: "pendingConversationClear.v1") }
        else { preferences.set(journal, forKey: "pendingConversationClear.v1") }
        preferences.synchronize()
    }

    @discardableResult func eraseConversationData(_ taskID: UUID?) -> Bool {
        let key = taskID?.uuidString ?? "all"
        setClearPhase(true, for: [key])
        return finishConversationClear(taskID, eraseText: true)
    }

    private func finishConversationClear(_ taskID: UUID?, eraseText: Bool) -> Bool {
        let key = taskID?.uuidString ?? "all"
        if eraseText {
            eraseConversationText(taskID)
            setClearPhase(false, for: [key])
        }
        guard clearConversationMemory(taskID) else { return false }
        setClearPhase(nil, for: [key])
        return true
    }

    private func clearConversationMemory(_ taskID: UUID?) -> Bool {
        let tasksCleared = forgetTaskMemory(taskID)
        let sitesCleared = forgetSiteMemory(taskID: taskID)
        return tasksCleared && sitesCleared
    }

    private func invalidateConversation(_ taskID: UUID?, removed: Set<UUID>, keepDrafts: Bool = false) {
        readingRequests.invalidateConversations(taskID, keepDrafts: keepDrafts)
        goalConversations.invalidate(taskID, messages: removed)
        for key in Array(retryHints.keys) where taskID == nil || key == taskID || retrySources[key].map(removed.contains) == true {
            retryHints[key] = nil
            retrySources[key] = nil
        }
        if taskID == nil || feedback?.taskID == taskID { dismissFeedback() }
        if taskID == nil || commandOwner == taskID || conversationTaskID == taskID {
            pendingNavigation = nil
            requestedReplyID = nil
            suspendedBar = nil
            restoredEditorSelection = nil
            commandParked = false
            cancelDialogue()
            voiceInput.cancel()
            composerMarked = false
            command = ""
            barContext.reset()
        } else {
            dialogueTurns.removeAll { $0.messageID.map(removed.contains) == true }
        }
    }

    private func eraseConversationText(_ taskID: UUID?) {
        let removed = Set(messages.lazy.filter { taskID == nil || $0.taskID == taskID }.map(\.id))
        invalidateConversation(taskID, removed: removed)
        if let taskID {
            messages.removeAll { $0.taskID == taskID }
            conversationDrafts[taskID] = nil
            alternateDrafts[taskID] = nil
        } else {
            messages.removeAll()
            predictionEngine.reset()
            conversationDrafts.removeAll()
            alternateDrafts.removeAll()
        }
        persistClearedConversation()
    }

    private func persistClearedConversation() {
        if messages.isEmpty {
            preferences.removeObject(forKey: "conversation.v1")
        } else if let data = try? JSONEncoder().encode(messages) {
            preferences.set(data, forKey: "conversation.v1")
        }
    }

    func resumePendingConversationClear() {
        guard !(preferences === UserDefaults.standard && MemoryDatabase.runsChecks) else { return }
        for (key, eraseText) in pendingConversationClears {
            if key == "all" { _ = finishConversationClear(nil, eraseText: eraseText) }
            else if let taskID = UUID(uuidString: key) {
                _ = finishConversationClear(taskID, eraseText: eraseText)
            }
        }
    }
    @discardableResult func clearLocalData(_ kind: LocalDataKind) async -> Bool {
        guard canClearLocalData else { return false }
        switch kind {
        case .interfaces:
            adaptive.invalidate()
            adaptive.cache.clear()
            interfaceMemory.resetUserRecipes()
            agent.preparedRequest = nil
        case .web: await browser.clearResourceCache()
        case .pages:
            guard forgetSiteMemory(taskID: nil) else { return false }
            clearRecentSessions()
        case .conversations: return clearChatMessages()
        }
        return true
    }
}
