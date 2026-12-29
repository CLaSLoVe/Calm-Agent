import Foundation

struct HistoryEntry: Codable, Identifiable {
    var id = UUID()
    var date: Date
    var title: String
    var url: String
    var kind: String
}
struct DeliveredDocument: Codable {
    let view:UUID
    let directory:UUID
}
struct GoalReceipt: Codable, Equatable {
    let goal: UUID
    let attempt: UUID
    let revision: Int
}
// A model handle is scoped to one snapshot. Keep the original identity for a
// displayed choice even if the list is reordered or the conversation reopens.
struct ProjectChoice: Codable, Equatable {
    let id: UUID
    let selected: UUID
    let members: [UUID]
    let revision: Int
    let control: TaskControl?
    let controlState: ControlState?

    @MainActor init?(_ id: UUID, in model: AppModel, control:TaskControl? = nil) {
        guard let view = model.work.view(id), view.resourceOnly != true, model.work.snapshot.trash?[id] == nil,
              let artifact = model.work.artifact(view.selected),
              view.artifacts.allSatisfy({ model.work.artifact($0) != nil }) else { return nil }
        self.id = id
        selected = view.selected
        members = view.artifacts
        revision = artifact.revision
        self.control = control
        if let control {
            guard control == .resume || control == .restart, let task = model.libraryQuickTask(id),
                  model.commandControls(for:task).contains(control) else { return nil }
            let state = ControlState(task,in:model)
            guard state.phase == .paused else { return nil }
            controlState = state
        } else { controlState = nil }
    }
}
struct ChatMessage: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var taskID: UUID? = nil
    var requestID: UUID? = nil
    let text: String
    let isUser: Bool
    var receipt: GoalReceipt?
    var deliveredDocuments:[DeliveredDocument]?
    var references: [DocumentReference]?
    var commandApplication: String? = nil
    var requestsApplicationName: Bool? = nil
    var verifiedMemoryResult: Bool? = nil
    var delegatedDirectory: String? = nil
    var excludedFromRecall: Bool? = nil
    var acceptanceCriteria: [String]?
    var localFileIDs: [UUID]?
    var localFileSource: UUID?
    var processTextFiles: Bool?
    var issueSource: String? = nil
    var issueResource: UUID? = nil
    var issueOperation: String? = nil
    var issueResolved: Bool? = nil
    var issuePromoted: Bool? = nil
    var pendingReminder: SavedReminder? = nil
    var replyChoices: [DialogueChoice]?
    var projectChoices: [Int: ProjectChoice]?
}
