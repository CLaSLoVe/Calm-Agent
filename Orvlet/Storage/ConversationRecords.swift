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
}
