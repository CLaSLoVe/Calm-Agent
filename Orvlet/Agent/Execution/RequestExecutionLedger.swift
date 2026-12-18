import Foundation
import CryptoKit

nonisolated struct ToolConflict {
    private let binding: Data

    static func version(_ records: [[String: Any]]) throws -> String {
        let rows = try records.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]).base64EncodedString() }.sorted()
        return Data(SHA256.hash(data: try JSONEncoder().encode(rows))).base64EncodedString()
    }

    init(scope: UUID, operation: [String], version: String) throws {
        binding = try JSONEncoder().encode([scope.uuidString, version] + operation)
    }

    func choice(_ action: String, object: String? = nil) -> String {
        var data = binding
        data.append(contentsOf: action.utf8)
        data.append(0)
        data.append(contentsOf: (object ?? "").utf8)
        return Data(SHA256.hash(data: data).prefix(16)).base64EncodedString()
    }

    static func observation(_ status: String, _ details: [String: Any]) -> [String: Any] {
        details.merging(["status": status, "verified": false, "operationPerformed": false]) { _, fixed in fixed }
    }
}

protocol ConfirmedOperationFailure: Error {}

struct EffectUnconfirmed: LocalizedError {
    var errorDescription: String? { "The result is still unconfirmed. The operation was not repeated." }
}

@MainActor
enum EffectConfirmation {
    static func observe<Value>(seconds: TimeInterval, interval: Duration = .milliseconds(300),
                               read: @escaping @MainActor () async throws -> Value?) async throws -> Value {
        let clock = ContinuousClock()
        let fastDeadline = clock.now + .seconds(seconds)
        let deadline = fastDeadline + .seconds(120)
        func poll(until end: ContinuousClock.Instant, every delay: Duration) async throws -> Value {
            let left = clock.now.duration(to:end).components
            let remaining = Double(left.seconds) + Double(left.attoseconds) / 1e18
            guard remaining > 0 else { throw URLError(.timedOut) }
            return try await DecisionLimit.run(seconds:remaining) {
                while true {
                    try Task.checkCancellation()
                    if let receipt = try await read() {
                        try Task.checkCancellation()
                        return receipt
                    }
                    try await Task.sleep(for:delay)
                }
            }
        }
        do { return try await poll(until:fastDeadline,every:interval) }
        catch let error as URLError where error.code == .timedOut {
            guard let run = RequestRun.current, ToolExecutionScope.current?.effectStarted == true else { throw EffectUnconfirmed() }
            run.observingIssuedEffect = true
            defer { run.observingIssuedEffect = false }
            do { return try await poll(until:deadline,every:max(interval,.seconds(2))) }
            catch let error as URLError where error.code == .timedOut { throw EffectUnconfirmed() }
        }
    }
}

struct ToolVerification {
    let reply: String
    var needsInput = false
    var options: [DialogueChoice] = []
    var cardEdit = false
}

@MainActor
final class ToolExecutionContext {
    #if DEBUG
    static var candidateForCheck: ((String) -> String)?
    static var beforeExecutionCheck: ((String) throws -> Void)?
    static var afterIssuedCheck: (@MainActor () async throws -> Void)?
    #endif
    var verification: ToolVerification?
    private(set) var observations: Set<Data>?

    // Producers supply stable facts after filtering, before transport IDs or timestamps are added.
    func observe(_ facts: [Any]) {
        var ids = observations ?? []
        for fact in facts {
            guard let bytes = try? JSONSerialization.data(withJSONObject:fact,options:[.sortedKeys,.fragmentsAllowed]) else { continue }
            ids.insert(Data(SHA256.hash(data:bytes)))
        }
        observations = ids
    }

    let operationID = UUID()
    var programVersions = Set<String>()
    var readBackViews = [UUID]()
    var deliveryTarget: DeliveryGoal.Binding?
    var amendingCardPatch = false
    var cardDraft: ProgramWorkspace.CardDraft?
    var reviewedRead: OperationReview.NextRead?
    var reviewedSubmission = false
    var requiredSignals: Set<ProjectSignal>?
    var requiredInteractions = Set<String>()
    var requiredClipboard = Set<ClipboardFormat>()
    var requiredOutputClipboard = Set<ClipboardFormat>()
    var deliveryEvidence: DeliveryGoal.Evidence?
    var fileGoals = [DeliveryGoal]()
    var outcomes: [RequestExecutionLedger.Outcome] = []

    // Check the declared destinations before issuing any writes. Reserve explicit
    // names first, just as record(_:for:outcomes:existing:) does for receipts.
    func validateFileNames(_ names:[String]) throws {
        var remaining = names
        for goal in fileGoals.sorted(by:{ $0.filename != nil && $1.filename == nil }) {
            guard let index = remaining.firstIndex(where:{ goal.filename == nil || goal.filename == $0 }) else {
                throw ToolArgumentError(path:"$.goal",issue:"No file was written. Bind each file goal to a distinct output with its declared filename.",reasonCode:"file_destination_mismatch")
            }
            remaining.remove(at:index)
        }
    }

    func confirmProject(_ artifact: WorkArtifact) {
        outcomes.append(.project(artifact.id, revision:artifact.revision))
    }
    var edit: ProjectEdit?
    var bindNewViews: (([UUID]) throws -> Void)?
    var notApplied = false
    var effectStarted = false
    var closesGoal = false
}

// Only the validator knows which part of a proposal was evaluated in isolation.
// A field-scoped correction must leave its inputs and delivery parameters intact.
enum DraftScope {
    case definition
    case field(String)
}

enum ToolExecutionScope {
    @TaskLocal static var current: ToolExecutionContext?

    @MainActor static func checkingDraft<T>(_ draft: DraftScope?, _ validate: @MainActor () async throws -> T) async throws -> T {
        do { return try await validate() }
        catch {
            try Task.checkCancellation()
            guard let draft, let scope = current, !scope.effectStarted, scope.outcomes.isEmpty,
                  scope.verification == nil, scope.readBackViews.isEmpty else { throw error }
            var issue: ToolArgumentError
            if let failure = error as? ToolArgumentError { issue = failure }
            else if let script = error as? TaskCodeError {
                let path = if case .field(let key) = draft { "$." + key } else { "$.actions" }
                issue = ToolArgumentError(path:path,issue:script.localizedDescription)
            } else { throw error }
            issue.rejectedDraft = draft
            issue.cardDraft = scope.cardDraft
            throw issue
        }
    }
}

@MainActor
final class RequestExecutionLedger {
    enum Outcome: Hashable {
        case project(UUID, revision:Int)
        case existingState(UUID, revision:Int)
        case file(UUID, name:String)
        case effect(UUID)
        case presentation(UUID)
        case preference(subject:String, instruction:String)
        case playback(UUID, navigation:Int, generation:Int, playing:Bool)
        case answer

        func matches(_ output:DeliveryGoal, existing:Set<UUID>) -> Bool {
            switch self {
            case .file(_,let name): return output.evidence == .file && (output.filename == nil || output.filename == name)
            case .project(let id,_):
                if let binding = output.binding { return binding.artifact == id }
                return output.evidence == .project && output.target == "new" && !existing.contains(id)
            case .existingState(let id,let version):
                return output.evidence == .project && output.operation == nil &&
                    output.binding == DeliveryGoal.Binding(artifact:id,revision:version)
            case .answer: return output.evidence == .answer
            case .effect, .presentation, .playback, .preference: return output.evidence == .effect && output.binding == nil
            }
        }
    }
    struct Receipt {
        let result: [String: Any]
        let verification: ToolVerification?
        var signature: String?
        var readbackSignature: String?
        var artifact: DeliveryGoal.Binding?
        var outcome: Outcome?
    }
    enum Entry {
        case running(Task<Receipt, Error>)
        case succeeded(Receipt)
    }

    enum EffectScope: Hashable {
        case unrestricted
        case result(UUID)
        case capability(AgentToolName)
    }
    private final class Effects {
        var pending: [UUID: (revision: UUID, result: EffectScope)] = [:]
        var unconfirmed = Set<EffectScope>()
    }
    private let revision = UUID()
    var conflictScope: UUID { revision }
    private let effects: Effects
    init() { effects = Effects() }
    private init(effects: Effects) { self.effects = effects }
    func nextRevision() -> RequestExecutionLedger { RequestExecutionLedger(effects: effects) }

    func reserve(_ result: EffectScope) -> UUID {
        let token = UUID()
        effects.pending[token] = (revision, result)
        return token
    }

    func settle(_ token: UUID, uncertain: Bool) {
        guard let effect = effects.pending.removeValue(forKey: token) else { return }
        if uncertain { effects.unconfirmed.insert(effect.result) }
    }

    func conflicts(with result: EffectScope) -> Bool {
        func overlaps(_ prior: EffectScope) -> Bool { result == .unrestricted || prior == .unrestricted || prior == result }
        return effects.unconfirmed.contains(where: overlaps) || effects.pending.values.contains {
            $0.revision != revision && overlaps($0.result)
        }
    }
    var calendars:[String:ScheduleCalendar] = [:]
    var nextCalendarPages:[String:OperationReview.NextRead] = [:]
    var events:[String:ScheduleEvent] = [:]
    var cardObjects: [String:ObservedCardObject] = [:]
    var observedRevisions: [UUID: Int] = [:]
    var latestVerifiedStep: ToolVerification?
    // Only the receipt that closed this declaration can speak for the whole request.
    // Diagnostics may discard transient step results without erasing committed work.
    private var closingGoal: Int?
    var verificationForFinish: ToolVerification? {
        guard !awaitingReceipt, uncertainGoals.isEmpty else { return nil }
        guard declared else { return latestVerifiedStep }
        guard complete, let closingGoal else { return nil }
        return fulfilled[closingGoal]?.verification
    }

    func invalidateCompletion() { closingGoal = nil }

    private(set) var deliveries: [DeliveryGoal] = []
    var declared: Bool { !deliveries.isEmpty }
    private(set) var fulfilled: [Int: Receipt] = [:]
    // A conversational answer may accompany a delivered edit. A proposed edit
    // or a reply string alone is never evidence of a change.
    var completedEditReplies: [String] {
        var replies = [String]()
        for index in deliveries.indices {
            guard let proof = fulfilled[index]?.verification, proof.cardEdit,
                  !proof.reply.isEmpty, !replies.contains(proof.reply) else { continue }
            replies.append(proof.reply)
        }
        return replies
    }
    private var checkpointTokens = Set<UUID>()
    var logicalSteps = [String:String]()
    var entries: [String: Entry] = [:]
    var hasUnconfirmed: Bool { !effects.unconfirmed.isEmpty }
    var awaitingReceipt: Bool { !effects.pending.isEmpty || !effects.unconfirmed.isEmpty }
    var hasEffects: Bool { !entries.isEmpty || !effects.pending.isEmpty || !effects.unconfirmed.isEmpty }
    var uncertainGoals = Set<Int>()
    var folderFiles = [UUID:FolderWorkspace.SavedFile]()
    var hasGoals: Bool { declared }
    var complete: Bool { declared && fulfilled.count == deliveries.count }

    func needsProgramEdit(_ item: WorkArtifact) -> Bool {
        deliveries.enumerated().contains { index, goal in
            fulfilled[index] == nil && goal.evidence == .project && goal.operation == nil &&
                goal.binding == DeliveryGoal.Binding(artifact: item.id, revision: item.revision)
        }
    }

    func declare(_ outputs: [DeliveryGoal]) throws {
        try DeliveryGoal.validate(outputs)
        guard !declared || deliveries == outputs else {
            throw ToolArgumentError(path:"$.deliveries",issue:"The requested outputs are already recorded. Continue the outstanding goals.")
        }
        deliveries = outputs
    }

    var deliveryStatus: [[String:Any]] {
        deliveries.enumerated().map { index, item in
            var row: [String:Any] = ["goal":index, "result":item.result, "evidence":item.evidence.rawValue,
                "status":uncertainGoals.contains(index) ? "unconfirmed" : fulfilled[index] == nil ? "pending" : "verified"]
            row["target"] = item.binding?.artifact.uuidString ?? item.target
            row["operation"] = item.operation
            row["filename"] = item.filename
            row["signals"] = item.signals?.map(\.rawValue)
            row["interactions"] = item.interactions
            row["clipboard"] = item.clipboard?.rawValue
            row["outputClipboard"] = item.outputClipboard?.rawValue
            row["revision"] = fulfilled[index]?.artifact?.revision ?? item.binding?.revision
            return row
        }
    }

    func currentRevision(_ binding: DeliveryGoal.Binding) -> Int {
        fulfilled.values.compactMap { $0.artifact }.filter { $0.artifact == binding.artifact }
            .map(\.revision).max() ?? binding.revision
    }

    func resolveGoal(_ proposed: Int?) throws -> Int? {
        if let proposed {
            guard deliveries.indices.contains(proposed) else {
                throw ToolArgumentError(path:"$.goal",issue:"Choose an existing requested goal. Do not invent another goal to repeat an action.",reasonCode:"invalid_goal_index")
            }
            return proposed
        }
        return nil
    }

    func record(_ receipt:Receipt, for indexes:[Int], outcomes:[Outcome], existing:Set<UUID>) {
        var used = Set(fulfilled.values.compactMap(\.outcome))
        let ordered = indexes.sorted { lhs,rhs in
            let a = deliveries[lhs], b = deliveries[rhs]
            return (a.filename != nil || a.binding != nil) && (b.filename == nil && b.binding == nil)
        }
        for index in ordered {
            let output = deliveries[index]
            guard let outcome = outcomes.first(where:{ !used.contains($0) && $0.matches(output,existing:existing) }) else { continue }
            var proof = receipt
            proof.outcome = outcome
            if case .project(let id,let version) = outcome { proof.artifact = .init(artifact:id,revision:version) }
            guard fulfilled[index] == nil, !uncertainGoals.contains(index),
                  let verification = proof.verification, !verification.needsInput else { continue }
            if case .existingState(let id, let version) = outcome {
                guard let expected = output.binding, currentRevision(expected) == version else { continue }
                proof.artifact = .init(artifact:id,revision:version)
            } else if let expected = output.binding {
                guard let actual = proof.artifact, actual.artifact == expected.artifact,
                      actual.revision > currentRevision(expected) else { continue }
            }
            fulfilled[index] = proof
            if complete { closingGoal = index }
            used.insert(outcome)
        }
    }

    static func signature(_ name: String, _ input: [String: Any], goal: Int?) -> String {
        let effect = input.filter { !["complete", "goal", "authorization", "editReply"].contains($0.key) }
        let data = (try? JSONSerialization.data(withJSONObject: effect, options: [.sortedKeys])) ?? Data()
        return "\(goal.map(String.init) ?? "unassigned"):\(name):" + Data(SHA256.hash(data:data)).base64EncodedString()
    }
}

@MainActor
extension AgentController {
    func verifyEffect(_ reply: String, needsInput: Bool = false, options: [DialogueChoice] = [], cardEdit: Bool = false) {
        #if DEBUG
        let candidate = replyKind == .information ? ToolExecutionContext.candidateForCheck?(reply) ?? reply : reply
        #else
        let candidate = reply
        #endif
        let proof = ToolVerification(reply: candidate, needsInput: needsInput, options: options, cardEdit: cardEdit)
        if let scope = ToolExecutionScope.current { scope.verification = proof } else { lastToolVerification = proof }
    }

    // The producer supplies the ID it committed or operated on, never a display handle.
    func verifyProject(_ id: UUID, _ reply: String, cardEdit: Bool = false) throws {
        guard let item = model.work.artifact(id) else { throw EffectUnconfirmed() }
        ToolExecutionScope.current?.confirmProject(item)
        verifyEffect(reply, cardEdit:cardEdit)
    }

    func verifyOperation(_ reply: String, cardEdit: Bool = false) {
        if let scope = ToolExecutionScope.current { scope.outcomes.append(.effect(scope.operationID)) }
        verifyEffect(reply, cardEdit:cardEdit)
    }

    func verifyPresentation(_ views: [WorkView], _ reply: String) {
        // A repeated observation of the same visible objects carries the same proof.
        ToolExecutionScope.current?.outcomes.append(contentsOf: views.map { .presentation($0.id) })
        verifyEffect(reply)
    }

    func verifyAnswer(_ reply: String) {
        ToolExecutionScope.current?.outcomes.append(.answer)
        verifyEffect(reply)
    }

    var effectReply: String {
        if let scope = ToolExecutionScope.current { return scope.verification?.reply ?? "" }
        return lastToolVerification?.reply ?? ""
    }
}

// A checkpoint contains immutable delivery identities. It carries no executable calls,
// credentials, transient resource handles or permission to choose a target.
struct DeliveryCheckpoint: Codable {
    struct Proof: Codable {
        let artifact: UUID
        let revision: Int
        let file: UUID?
        let signature: String
    }
    let id: UUID
    let deliveries: [DeliveryGoal]
    let proofs: [Int:Proof]
    let tokens: Set<UUID>

    @MainActor func validate(in work:WorkRepository) throws {
        try DeliveryGoal.validate(deliveries)
        guard !proofs.isEmpty, proofs.count < deliveries.count, !tokens.isEmpty,
              deliveries.allSatisfy({ $0.operation == nil && ($0.target == nil || $0.target == "new") && $0.evidence != .effect })
        else { throw PipelineFailure.targetUnavailable }
        var outcomes = Set<RequestExecutionLedger.Outcome>()
        for (index,proof) in proofs {
            guard deliveries.indices.contains(index), let item = work.artifact(proof.artifact),
                  item.revision == proof.revision, work.design(item.id) != nil,
                  work.snapshot.views.values.contains(where:{ $0.resourceOnly != true && $0.artifacts.contains(item.id) })
            else { throw PipelineFailure.targetUnavailable }
            let outcome:RequestExecutionLedger.Outcome
            if let id = proof.file {
                guard let file = item.file, file.directoryID == id else { throw PipelineFailure.targetUnavailable }
                try file.verifyContents()
                outcome = .file(id,name:file.name)
            } else {
                outcome = .project(item.id,revision:item.revision)
            }
            guard outcome.matches(deliveries[index],existing:[]), outcomes.insert(outcome).inserted else {
                throw PipelineFailure.targetUnavailable
            }
        }
    }
}

extension RequestExecutionLedger {
    func checkpoint(in work:WorkRepository, token:UUID) -> DeliveryCheckpoint? {
        guard declared, !complete, !fulfilled.isEmpty, !hasUnconfirmed,
              deliveries.allSatisfy({ $0.binding == nil }) else { return nil }
        var proofs = [Int:DeliveryCheckpoint.Proof]()
        for (index,receipt) in fulfilled {
            guard let signature = receipt.signature else { return nil }
            switch receipt.outcome {
            case .file(let id,_):
                guard let item = work.snapshot.artifacts.values.first(where:{ $0.file?.directoryID == id }),
                      item.file?.localOnly != true else { return nil }
                proofs[index] = .init(artifact:item.id,revision:item.revision,file:id,signature:signature)
            case .project(let id,let revision):
                proofs[index] = .init(artifact:id,revision:revision,file:nil,signature:signature)
            default: return nil
            }
        }
        var tokens = checkpointTokens
        tokens.insert(token)
        let saved = DeliveryCheckpoint(id:UUID(),deliveries:deliveries,proofs:proofs,tokens:tokens)
        guard (try? saved.validate(in:work)) != nil else { return nil }
        checkpointTokens = tokens
        return saved
    }

    func restore(_ saved:DeliveryCheckpoint, in work:WorkRepository) throws {
        try saved.validate(in:work)
        try declare(saved.deliveries)
        checkpointTokens = saved.tokens
        for (index,proof) in saved.proofs {
            var receipt = Receipt(result:["verified":true],verification:ToolVerification(reply:""),signature:proof.signature)
            if let id = proof.file, let file = work.artifact(proof.artifact)?.file {
                receipt.outcome = .file(id,name:file.name)
            } else {
                receipt.artifact = .init(artifact:proof.artifact,revision:proof.revision)
                receipt.outcome = .project(proof.artifact,revision:proof.revision)
            }
            fulfilled[index] = receipt
        }
    }
}
