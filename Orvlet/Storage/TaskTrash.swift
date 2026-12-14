import Combine
import Foundation

struct TrashedTask: Codable, Identifiable {
    let id: UUID
    let date: Date
    var title: String
    let symbol: String
    var messages: [ChatMessage]
    let task: SideTask?
    let view: WorkView?
    let goals: [WorkGoal]
    let attempts: [WorkAttempt]

    var results: Set<UUID> { Set(view?.artifacts ?? []).union(goals.flatMap(\.results)) }
}

struct TrashedResult: Codable {
    var artifact: WorkArtifact
    let design: WorkDesign?
}

extension AppModel {
    var trashedTasks: [TrashedTask] {
        var items = (work.snapshot.trash ?? [:]).values.sorted {
            $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date
        }
        let groups = Dictionary(grouping: items.indices, by: { items[$0].title })
        for group in groups.values where group.count > 1 {
            for (position, index) in group.reversed().enumerated() {
                items[index].title += " (\(position + 1))"
            }
        }
        return items
    }

    func trashRecords(for requested: Set<UUID>) -> [TrashedTask] {
        let date = Date()
        let conversations = Dictionary(grouping: messages, by: \.taskID)
        let tasks = Dictionary((archivedTaskHistory + sideTasks).map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let goals = Dictionary(grouping: work.snapshot.goals.values, by: \.taskID)
        let attempts = Dictionary(grouping: work.snapshot.attempts.values, by: \.goalID)
        return taskHistoryItems.filter { requested.contains($0.id) }.map { item in
            let view = work.view(item.id)
            let owned = goals[item.id] ?? []
            var transcript = conversations[item.id] ?? []
            for i in transcript.indices { transcript[i].pendingReminder = nil }
            return TrashedTask(id: item.id, date: date, title: item.title, symbol: item.symbol,
                messages: transcript, task: view == nil ? tasks[item.id] : nil, view: view,
                goals: owned, attempts: owned.flatMap { attempts[$0.id] ?? [] })
        }
    }

    func restoreFromTrash(_ id: UUID, openConversation: Bool = true) {
        guard let entry = work.snapshot.trash?[id] else { return }
        do {
            var history = archivedTaskHistory.filter { $0.id != id }
            if var task = entry.task ?? entry.view.map({ SideTask(id: id, kind: .workspace, title: $0.title) }) {
                task.prepareForClose(at: entry.date)
                task.hidden = true
                history.append(task)
            }
            let conversation = messages.filter { $0.taskID != id } + entry.messages
            if persistHistory && !isLiveTest {
                let chat = try JSONEncoder().encode(conversation)
                let archive = try historyArchive.encoded(history)
                preferences.set(chat, forKey: "conversation.v1")
                preferences.set(archive, forKey: "taskHistory.v1")
                guard preferences.data(forKey: "conversation.v1") == chat, preferences.data(forKey: "taskHistory.v1") == archive
                    else { throw CocoaError(.fileWriteUnknown) }
            }
            try work.restoreFromTrash(id)
            archivedTaskHistory = history
            messages = conversation
            lastActionError = nil
            if openConversation {
                selectChat(true, conversation: id)
                onCommandResize?(commandWindowHeight)
            }
        } catch {
            persistTaskHistory()
            persistConversation()
            lastActionError = error.localizedDescription
        }
    }

    func permanentlyDelete(_ entries: [UUID: Date]) {
        do {
            guard try attachmentStore.load() == attachmentDrafts else { throw CocoaError(.fileReadUnknown) }
            let attachments = entries.keys.flatMap { attachmentDrafts[$0] ?? [] }
            try work.purgeTrash(entries, attachments: attachments)
            for id in entries.keys { forgetLibraryCard(id) }
            objectWillChange.send()
            lastActionError = nil
            finishDiscardedFiles()
        } catch { lastActionError = error.localizedDescription }
    }
}
