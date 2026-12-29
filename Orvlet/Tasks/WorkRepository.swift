import Foundation

struct WorkGoal: Codable, Identifiable {
    enum Status: String, Codable { case running, completed, partial, waiting, stopped, delegated }
    let id: UUID
    var revision:Int?
    var request: String
    var taskID: UUID?
    var status: Status = .running
    var waitingFor: UUID?
    var results: [UUID] = []
    var checkpoint: DeliveryCheckpoint?
}

struct WorkAttempt: Codable, Identifiable {
    let id: UUID
    let goalID: UUID
    var started = Date()
    var finished: Date?
    var operations: [String] = []
    var effects: [UUID:WorkEffect]?
}

struct WorkEffect: Codable {
    enum State: String, Codable { case reserved, returned, verified, notApplied, unconfirmed }
    var goalRevision:Int?
    let operation: String
    var state: State = .reserved
    var newViews: [UUID]?
    var wholeGoal = false
}

struct WorkDefinition: Codable {
    var fields: [String] = []
    var actions: [TaskSurfaceAction] = []
    var checks: [TaskActionCheck]?
    var onCreate: String?
    var apiData: APIDataSpec?
    var runtime: TaskRuntimeSpec?
    var journal: ActionJournalSpec?
    var attachmentTray: Bool?
    var fileView: CollectionDesign?
    var privateState: Bool?
    var boundInputKey: String?
}

struct WorkArtifact: Codable, Identifiable {
    let id: UUID
    var goalID: UUID?
    var title: String
    var values: [String: String]
    var definition: WorkDefinition
    var source: String?
    var evidence: Data?
    // Live readings can advance without changing the saved project revision.
    var editableValues: [String:String] {
        guard let keys = definition.runtime?.keys else { return values }
        return values.filter { !keys.contains($0.key) }
    }
    var modelValues: [String:String] {
        AgentContext.modelValues(values, definition:definition)
    }
    var protectedInputs: [String:String]?
    var workflowOutput: LocalAttachment?
    var cardModel: CardModel?
    var cardConnection: CardConnection?
    var cardHistory: [CardTurn]?
    var contextTurnCount: Int?
    var contextConnection: String?
    var displayHistory: [CardTurn]? {
        definition.actions.first(where: { $0.workflow != nil })?.workflow?.history == true ? cardHistory : nil
    }
    var workflowContext: [CardTurn] {
        guard let turns = displayHistory else { return [] }
        guard let count = contextTurnCount else { return turns }
        guard (0...turns.count).contains(count) else { return [] }
        return Array(turns.suffix(count))
    }

    @MainActor func workflowContext(for settings: AppSettings) -> [CardTurn] {
        if let contextConnection {
            guard contextConnection == settings.cardContextID else { return [] }
        } else if let cardConnection, !cardConnection.matches(settings, owner: id) {
            return []
        }
        return workflowContext
    }

    mutating func inheritHistory(from prior: WorkArtifact) {
        if id == prior.id {
            cardModel = prior.cardModel
            cardConnection = prior.cardConnection
        }
        cardHistory = prior.cardHistory
        contextConnection = prior.contextConnection
        let current = definition.actions.compactMap(\.workflow).first
        let old = prior.definition.actions.compactMap(\.workflow).first
        contextTurnCount = current?.sharesModelContext(with: old) == true ? prior.contextTurnCount : 0
    }

    @MainActor mutating func recordTurn(_ workflow: ProjectProgram, input: String, output: String, settings: AppSettings) {
        guard let turns = workflow.appendingTurn(to: cardHistory ?? [], input: input, output: output) else { return }
        contextTurnCount = min(turns.count, workflowContext(for: settings).count + 1)
        contextConnection = settings.cardContextID
        cardHistory = turns
    }
    var outputPredatesWorkflow: Bool?
    var file: WorkFile?
    var revision = 1
    var checked = Date()
    var status = "Ready"
    var issue: String?
    var modelFailure: CardModelFailure.Diagnosis?
    var runtimeIssue: String?
    var journalHistory: JournalHistory?
    var runtimeState: TaskRuntimeState?
    var automaticRefreshPaused: Bool?
    var native: SideTask?

    mutating func prepareForClose(at now: Date, allowBackground: Bool = false) {
        if let spec = definition.runtime, !(allowBackground && spec.continueWhenClosed == true), runtimeState?.phase != .paused, runtimeState?.phase != .stopped {
            for source in spec.sources { values[source.key] = source.value(at: now) }
            var state = runtimeState ?? TaskRuntimeState()
            state.phase = .paused
            state.pausedAt = now
            runtimeState = state
            status = "Paused"
        }
        if definition.apiData != nil { automaticRefreshPaused = true }
        if status == "Updating…" { status = "Stopped" }
        if var resource = native {
            resource.prepareForClose(at: now)
            native = resource
            values = resource.state
            status = resource.status
        }
    }
}

extension SideTask {
    mutating func prepareForClose(at now: Date) {
        if let spec = taskSurface?.runtime, runtimeState?.phase != .paused, runtimeState?.phase != .stopped {
            for source in spec.sources { liveValues?[source.key] = source.value(at: now) }
            var state = runtimeState ?? TaskRuntimeState()
            state.phase = .paused
            state.pausedAt = now
            runtimeState = state
            status = "Paused"
        }
        if taskSurface?.apiData != nil { automaticRefreshPaused = true }
        if kind == .timer { pauseCountdown(at: now, forHistory: false) }
        if isMediaTask { status = "Paused" }
        playing = false
        resumeOnHistoryRestore = nil
        pendingTimerReminderID = nil
        expires = nil
    }
}

struct WorkDesign: Codable {
    var markup: CardMarkup?
    var card: DataCardPreset?
    var preset: String?
    var previousLocalVersion: LocalCardVersion?
    var earlierLocalVersions: [LocalCardVersion]?

    mutating func recordVersion(_ version: LocalCardVersion, restoring: Bool = false) {
        var earlier = earlierLocalVersions ?? []
        if restoring {
            previousLocalVersion = earlier.popLast() ?? version
        } else {
            if let prior = previousLocalVersion, prior.viewID == version.viewID {
                earlier.append(prior)
                var remaining = CardProgram.storageBudget
                let encoder = ResourceArchive().encoder()
                earlier = Array(earlier.reversed().prefix { previous in
                    guard let data = try? encoder.encode(previous) else { return false }
                    remaining -= data.count
                    return remaining >= 0
                }.reversed())
            } else {
                earlier.removeAll()
            }
            previousLocalVersion = version
        }
        earlierLocalVersions = earlier.isEmpty ? nil : earlier
    }
}

struct WorkView: Codable, Identifiable {
    enum Layout: String, Codable { case single, together, select }
    let id: UUID
    var artifacts: [UUID]
    var selected: UUID
    var layout: Layout
    var title: String
    var markup: CardMarkup?
    var composition: WorkComposition?
    var hidden = false
    var closed: Bool?
    var resourceOnly: Bool?
    var height: Double?
    var draftInputs: [String:String]?
    var inputIssue: String?
    var reminder: CardReminderRule?
    var context: WorkViewContext?
}

struct WorkViewContext: Codable {
    let created: Date
    let intent: String?
    let recipe: UUID?
    let workspace: UUID?
    let attachmentTray: Bool?
    let firstInteraction: Bool?
    let recovering: Bool?
    let customCompact: Bool?
    let height: Double?
    let detail: String

    init(_ task: SideTask) {
        created = task.created
        intent = task.intent
        recipe = task.interfaceRecipeID
        workspace = task.codexWorkspaceID
        attachmentTray = task.showsAttachmentTray
        firstInteraction = task.firstInteractionSucceeded
        recovering = task.awaitingInteractionRecovery
        customCompact = task.customCompact
        height = task.intrinsicCardHeight
        detail = task.detail
    }

    func materialize(_ view: WorkView) -> SideTask {
        var task = SideTask(id: view.id, kind: .workspace, title: view.title)
        task.created = created
        task.intent = intent
        task.interfaceRecipeID = recipe
        task.codexWorkspaceID = workspace
        task.showsAttachmentTray = attachmentTray
        task.firstInteractionSucceeded = firstInteraction
        task.awaitingInteractionRecovery = recovering
        task.customCompact = customCompact
        task.intrinsicCardHeight = height
        task.detail = detail
        return task
    }
}

@MainActor
final class WorkRepository {
    var runtimeChange: ((UUID) -> Void)?
    struct Snapshot: Codable {
        var goals: [UUID: WorkGoal] = [:]
        var attempts: [UUID: WorkAttempt] = [:]
        var artifacts: [UUID: WorkArtifact] = [:]
        var designs: [UUID: WorkDesign] = [:]
        var views: [UUID: WorkView] = [:]
        var trash: [UUID: TrashedTask]?
        var recycledResults: [UUID: TrashedResult]?
        var programs: [UUID: ProgramLibrary]?
        var discardedFiles: [UUID: LocalAttachment]?
    }
    private(set) var snapshot = Snapshot()
    // Keep the exact values to read back until the next successful checkpoint.
    private var beforeLiveSamples: [UUID:[String:String]] = [:]
    private var appEditRevisions: [UUID: ClosedRange<Int>] = [:]
    private var appDrafts: [UUID: [String: String]] = [:]

    func rememberField(_ name: String, value: String, in id: UUID) {
        guard let item = artifact(id), item.definition.privateState == true,
              item.definition.fields.contains(name), value.utf8.count <= CardProgram.storageBudget else { return }
        var draft = appDrafts[id] ?? [:]
        draft[name] = value == item.values[name] ? nil : value
        guard CardProgram.fits(draft) else { return }
        appDrafts[id] = draft.isEmpty ? nil : draft
    }

    func draftFields(for id: UUID) -> [String:String] {
        guard let item = artifact(id), item.definition.privateState == true else { return [:] }
        return appDrafts[id]?.filter { item.definition.fields.contains($0.key) } ?? [:]
    }
    private let defaults: UserDefaults
    private var unreadable: [String:[UUID:Any]] = [:]
    private(set) var recoveryNeeded = false
    private var storageKey = "work.v1"
    private var verifiedResources: [String:ResourceArchive.FileIdentity]?
    private lazy var resourceFolder = AttachmentStore(defaults:defaults,desktop:defaults === UserDefaults.standard && !MemoryDatabase.runsChecks)
        .directory.appendingPathComponent("ProjectResources",isDirectory:true)
    private var decoder: JSONDecoder { ResourceArchive.decoder(folder:resourceFolder) }

    private func recover(_ data: Data) throws -> Snapshot {
        guard let root = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw CocoaError(.fileReadCorruptFile) }
        func records<T: Decodable>(_ key: String) throws -> [UUID:T] {
            guard let pairs = root[key] as? [Any], pairs.count.isMultiple(of:2) else { throw CocoaError(.fileReadCorruptFile) }
            var known = [UUID:T]()
            for index in stride(from:0,to:pairs.count,by:2) {
                guard let raw = pairs[index] as? String, let id = UUID(uuidString:raw),
                      known[id] == nil, unreadable[key]?[id] == nil else { throw CocoaError(.fileReadCorruptFile) }
                let record = pairs[index+1]
                let bytes = try JSONSerialization.data(withJSONObject:record,options:.fragmentsAllowed)
                if let value = try? decoder.decode(T.self,from:bytes) { known[id] = value }
                else { unreadable[key,default:[:]][id] = record }
            }
            return known
        }
        return try Snapshot(goals:records("goals"),attempts:records("attempts"),artifacts:records("artifacts"),
                            designs:records("designs"),views:records("views"),
                            trash:root["trash"] == nil ? nil : records("trash"),
                            recycledResults:root["recycledResults"] == nil ? nil : records("recycledResults"),
                            programs:root["programs"] == nil ? nil : records("programs"),
                            discardedFiles:root["discardedFiles"] == nil ? nil : records("discardedFiles"))
    }
    init(defaults: UserDefaults, recoverInterrupted: Bool = false) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "work.v1") {
            do { snapshot = try decoder.decode(Snapshot.self, from: data) }
            catch {
                recoveryNeeded = true
                do { snapshot = try recover(data) }
                catch {
                    unreadable.removeAll()
                    storageKey = "work.recovery.v1"
                    if let pending = defaults.data(forKey:storageKey) {
                        do { snapshot = try decoder.decode(Snapshot.self,from:pending) }
                        catch {
                            do { snapshot = try recover(pending) }
                            catch {
                                unreadable.removeAll()
                                defaults.set(pending,forKey:"work.recovery.unreadable." + UUID().uuidString)
                            }
                        }
                    }
                }
            }
            for (id, design) in snapshot.designs where design.markup?.program != nil {
                guard snapshot.artifacts[id]?.definition.privateState != true else { continue }
                snapshot.artifacts[id]?.definition.privateState = true
                snapshot.artifacts[id]?.protectedInputs = design.previousLocalVersion?.protectedInputs
            }
            for view in snapshot.views.values where view.markup?.program != nil {
                snapshot.artifacts[view.selected]?.definition.privateState = true
            }
            guard recoverInterrupted else { return }
            reconcileInterruptedGoals()
            for id in snapshot.attempts.keys where snapshot.attempts[id]?.finished == nil {
                snapshot.attempts[id]?.finished = Date()
            }
            for id in snapshot.artifacts.keys where snapshot.artifacts[id]?.status == "Updating…" {
                snapshot.artifacts[id]?.status = "Update unavailable"
                snapshot.artifacts[id]?.issue = "The update was interrupted. Refresh to try again."
            }
            save()
        }
    }
    private func reconcileInterruptedGoals() {
        let attempts = Dictionary(grouping: snapshot.attempts.values, by: \.goalID)
        for (id, var goal) in snapshot.goals where goal.status == .running || goal.status == .waiting {
            var unknown = false
            var destinations = [UUID]()
            let ordered = (attempts[id] ?? []).sorted {
                $0.started == $1.started ? $0.id.uuidString < $1.id.uuidString : $0.started < $1.started
            }
            for attempt in ordered {
                for (token, var effect) in (attempt.effects ?? [:]).sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                    let delivered = hasDestinations(effect, for: goal)
                    if effect.state == .reserved || effect.state == .unconfirmed {
                        effect.state = effect.wholeGoal && delivered ? .verified : .unconfirmed
                        snapshot.attempts[attempt.id]?.effects?[token] = effect
                    }
                    if effect.state == .unconfirmed { unknown = true }
                    if effect.wholeGoal, (effect.goalRevision ?? 0) == (goal.revision ?? 0),
                       effect.state == .verified, delivered {
                        destinations += effect.newViews ?? []
                    }
                }
            }
            for view in destinations {
                for result in snapshot.views[view]?.artifacts ?? [] where !goal.results.contains(result) {
                    goal.results.append(result)
                }
            }
            if unknown { goal.status = .waiting }
            else if let first = destinations.first {
                goal.taskID = first
                goal.status = .completed
            } else if goal.status == .running { goal.status = .partial }
            snapshot.goals[id] = goal
        }
    }

    func captureViewContext(_ tasks: [SideTask]) {
        for task in tasks where task.kind == .workspace && snapshot.views[task.id] != nil {
            snapshot.views[task.id]?.context = WorkViewContext(task)
        }
    }

    func prepareForLaunch() {
        for (id, var artifact) in snapshot.artifacts {
            if let design = snapshot.designs[id], design.markup == nil || design.preset != nil,
               let upgraded = artifact.definition.apiData?.upgradingSavedPreset(design.card, state: artifact.values) {
                snapshot.designs[id]?.card = upgraded.card
                artifact.definition.fields = upgraded.inputControls.map(\.key)
                artifact.definition.apiData = upgraded
                artifact.definition.apiData?.card = nil
                snapshot.artifacts[id] = artifact
            }
            guard var page = artifact.native, page.kind == .web else { continue }
            page.playing = false
            page.status = "Resume page"
            artifact.native = page
            artifact.values = page.state
            artifact.status = page.status
            snapshot.artifacts[id] = artifact
        }
        for view in snapshot.views.values where view.hidden && view.closed != true {
            snapshot.views[view.id]?.closed = true
        }
        let now = Date()
        let open = Set(snapshot.views.values.filter { $0.closed != true }.flatMap(\.artifacts))
        for id in Set(snapshot.views.values.flatMap(\.artifacts)).subtracting(open) {
            snapshot.artifacts[id]?.prepareForClose(at: now, allowBackground:true)
        }
    }

    func save() {
        do { try persist() }
        catch { recoveryNeeded = true }
    }

    private func persist() throws {
        let archive = ResourceArchive()
        var data = try archive.encoder().encode(snapshot)
        if !unreadable.isEmpty {
            guard var root = try JSONSerialization.jsonObject(with:data) as? [String:[Any]] else { throw CocoaError(.coderInvalidValue) }
            for (key,records) in unreadable {
                var pairs = root[key] ?? []
                let used = Set(stride(from:0,to:pairs.count,by:2).compactMap { (pairs[$0] as? String).flatMap(UUID.init(uuidString:)) })
                for (id,record) in records where !used.contains(id) { pairs += [id.uuidString,record] }
                root[key] = pairs
            }
            data = try JSONSerialization.data(withJSONObject:root)
        }
        let published = try archive.save(in:resourceFolder,verified:verifiedResources ?? [:])
        defaults.set(data, forKey:storageKey)
        guard defaults.data(forKey: storageKey) == data else { throw CocoaError(.fileWriteUnknown) }
        beforeLiveSamples.removeAll()
        if verifiedResources != published {
            if !recoveryNeeded, unreadable.isEmpty, storageKey == "work.v1", defaults.data(forKey:"work.recovery.v1") == nil,
               FileManager.default.fileExists(atPath:resourceFolder.path), defaults.synchronize(), defaults.data(forKey:storageKey) == data {
                ResourceArchive.prune(resourceFolder,keeping:Set(published.keys))
            }
            verifiedResources = published
        }
        for id in appDrafts.keys {
            guard let item = artifact(id), item.definition.privateState == true,
                  snapshot.views.values.contains(where: { $0.closed != true && $0.artifacts.contains(id) }) else {
                appDrafts[id] = nil
                continue
            }
            let pending = draftFields(for:id).filter { item.values[$0.key] != $0.value }
            appDrafts[id] = pending.isEmpty ? nil : pending
        }
    }

    private func commit<T>(publishing: Bool = false, _ change: () throws -> T) throws -> T {
        let previous = snapshot
        do {
            let result = try change()
            try persist()
            if publishing { ToolExecutionScope.current?.edit?.published(from: previous, to: snapshot, in: self) }
            return result
        } catch {
            snapshot = previous
            throw error
        }
    }

    func confirmDelivery(of views: [WorkView]) throws {
        guard let bytes = defaults.data(forKey:storageKey) else { throw EffectUnconfirmed() }
        let stored: Snapshot
        do { stored = try decoder.decode(Snapshot.self,from:bytes) }
        catch {
            let previous = unreadable
            unreadable = [:]
            defer { unreadable = previous }
            stored = try recover(bytes)
        }
        let encoder = ResourceArchive().encoder()
        encoder.outputFormatting=[.sortedKeys]
        func same<T:Encodable>(_ a:T,_ b:T) -> Bool {
            guard let lhs=try? encoder.encode(a), let rhs=try? encoder.encode(b) else { return false }
            return lhs==rhs
        }
        for view in views {
            guard let saved = stored.views[view.id], saved.selected == view.selected, saved.artifacts == view.artifacts,
                  saved.closed != true, saved.resourceOnly != true, saved.layout == view.layout,
                  saved.title == view.title, saved.hidden == view.hidden, same(saved.markup, view.markup),
                  same(saved.composition, view.composition), same(saved.reminder, view.reminder),
                  saved.artifacts.allSatisfy({ id in
                      guard let actual = stored.artifacts[id], let expected = snapshot.artifacts[id] else { return false }
                      if let file = actual.file, (try? file.verifyContents()) == nil { return false }
                      let published = beforeLiveSamples[id] ?? expected.values
                      return actual.revision == expected.revision && actual.values == published &&
                          actual.editableValues == expected.editableValues &&
                          actual.title == expected.title && same(actual.file, expected.file) &&
                          actual.native?.gallery == expected.native?.gallery &&
                          same(actual.definition,expected.definition) && stored.designs[id] != nil && same(stored.designs[id],snapshot.designs[id])
                  }) else { throw EffectUnconfirmed() }
        }
    }
    func begin(goalID: UUID, runID: UUID, request: String) {
        if snapshot.goals[goalID] == nil { snapshot.goals[goalID] = WorkGoal(id: goalID, request: request) }
        snapshot.goals[goalID]?.status = .running
        snapshot.goals[goalID]?.waitingFor = nil
        snapshot.attempts[runID] = WorkAttempt(id: runID, goalID: goalID)
        save()
    }
    func revise(_ goalID:UUID, request:String, revision:Int) {
        guard var goal=snapshot.goals[goalID], revision > (goal.revision ?? 0) else { return }
        goal.checkpoint = nil
        goal.request=request; goal.revision=revision; goal.status = .running
        snapshot.goals[goalID]=goal
        save()
    }
    private func hasDestinations(_ effect: WorkEffect, for goal: WorkGoal) -> Bool {
        guard let ids = effect.newViews, !ids.isEmpty else { return false }
        return ids.allSatisfy { id in
            guard let view = snapshot.views[id], view.closed != true, !view.hidden,
                  !view.artifacts.isEmpty, view.artifacts.contains(view.selected) else { return false }
            guard view.resourceOnly != true else { return false }
            return view.artifacts.allSatisfy { result in
                guard let artifact = snapshot.artifacts[result], snapshot.designs[result] != nil else { return false }
                if effect.wholeGoal, let owner = artifact.goalID, owner != goal.id, !goal.results.contains(result) { return false }
                if let file = artifact.file, (try? file.verifyContents()) == nil { return false }
                return true
            }
        }
    }

    func reserveEffect(runID:UUID, operation:String, newViews:[UUID]? = nil, wholeGoal:Bool = false) throws -> UUID {
        guard var attempt = snapshot.attempts[runID] else { throw AppError.message("Missing execution record.") }
        if let newViews {
            guard !newViews.isEmpty, Set(newViews).count == newViews.count,
                  newViews.allSatisfy({ snapshot.views[$0] == nil }) else { throw PipelineFailure.targetUnavailable }
        }
        let token = UUID()
        var effects = attempt.effects ?? [:]
        effects[token] = WorkEffect(goalRevision:snapshot.goals[attempt.goalID]?.revision ?? 0,operation:operation,newViews:newViews,wholeGoal:wholeGoal)
        attempt.effects = effects
        try persistReservation(attempt, token)
        return token
    }

    func bindNewViews(_ ids:[UUID], runID:UUID, token:UUID) throws {
        guard !ids.isEmpty, ids.allSatisfy({ snapshot.views[$0] == nil }) else { return }
        guard var attempt = snapshot.attempts[runID], let effect = attempt.effects?[token] else {
            throw AppError.message("Missing execution record.")
        }
        guard effect.newViews == nil else { return }
        attempt.effects?[token]?.newViews = ids
        try persistReservation(attempt, token)
    }

    private func persistReservation(_ attempt: WorkAttempt, _ token: UUID) throws {
        let run = attempt.id
        let previous = snapshot.attempts[run]
        snapshot.attempts[run] = attempt
        do {
            try persist()
            try confirmReservation(run, token)
        } catch {
            snapshot.attempts[run] = previous
            save()
            throw error
        }
    }

    private func confirmReservation(_ run:UUID,_ token:UUID) throws {
        guard defaults.synchronize(), let bytes = defaults.data(forKey:storageKey),
              let root = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              let pairs = root["attempts"] as? [Any], pairs.count.isMultiple(of:2),
              let index = stride(from:0,to:pairs.count,by:2).first(where:{ pairs[$0] as? String == run.uuidString }),
              let data = try? JSONSerialization.data(withJSONObject:pairs[index+1]),
              let saved = try? JSONDecoder().decode(WorkAttempt.self,from:data),
              let actual = saved.effects?[token], actual.state == .reserved,
              actual.newViews == snapshot.attempts[run]?.effects?[token]?.newViews else {
            throw AppError.message("Could not save the operation before execution.")
        }
    }

    func resumable(_ id:UUID) -> DeliveryCheckpoint? {
        guard let goal = snapshot.goals[id], goal.status == .partial, let saved = goal.checkpoint else { return nil }
        var verified = Set<UUID>()
        for attempt in snapshot.attempts.values where attempt.goalID == id {
            guard attempt.finished != nil else { return nil }
            for (token,effect) in attempt.effects ?? [:] {
                switch effect.state {
                case .notApplied: continue
                case .verified: verified.insert(token)
                default: return nil
                }
            }
        }
        guard verified == saved.tokens, (try? saved.validate(in:self)) != nil else { return nil }
        return saved
    }

    func settleEffect(runID:UUID, token:UUID, state:WorkEffect.State, checkpoint:DeliveryCheckpoint? = nil) {
        guard let prior = snapshot.attempts[runID]?.effects?[token]?.state, state != .reserved,
              prior == .reserved || (prior == .unconfirmed && (state == .verified || state == .notApplied)) else { return }
        // The receipt and its completed indexes must survive as one snapshot.
        if let goal = snapshot.attempts[runID]?.goalID, state != .notApplied {
            snapshot.goals[goal]?.checkpoint = checkpoint
        }
        snapshot.attempts[runID]?.effects?[token]?.state = state
        save()
    }

    func record(runID: UUID, operation: String) {
        snapshot.attempts[runID]?.operations.append(operation)
    }
    func finish(goalID: UUID, runID: UUID, status: WorkGoal.Status, taskID: UUID?, waitingFor question: UUID? = nil) {
        snapshot.goals[goalID]?.taskID = taskID
        snapshot.attempts[runID]?.finished = Date()
        snapshot.goals[goalID]?.status = status
        snapshot.goals[goalID]?.waitingFor = status == .waiting ? question : nil
        save()
    }

    // Waiting for a reply is different from waiting for an unconfirmed external effect.
    func stopWaitingForReply(_ question: UUID, owner: UUID) throws -> Bool {
        guard let goal = snapshot.goals.values.first(where: {
            $0.status == .waiting && $0.taskID == owner && $0.waitingFor == question
        }) else { return false }
        try commit {
            snapshot.goals[goal.id]?.status = .stopped
            snapshot.goals[goal.id]?.waitingFor = nil
        }
        return true
    }
    @discardableResult
    func retain(title: String, values: [String: String], definition: WorkDefinition, design: WorkDesign,
                goalID: UUID?, replacing id: UUID? = nil, source: String? = nil, evidence: Data? = nil, file: WorkFile? = nil) throws -> UUID {
        try commit {
            try stageArtifact(title: title, values: values, definition: definition, design: design,
                          goalID: goalID, replacing: id, source: source, evidence: evidence, file: file)
        }
    }

    func publishSurface(_ surface: TaskSurface, goalID: UUID?, replacing id: UUID?, file: WorkFile?,
                        prepare: (UUID) throws -> [WorkView]) throws -> (UUID, [WorkView]) {
        try commit(publishing: true) {
            let prior = id.flatMap { snapshot.artifacts[$0] }
            let priorDesign = id.flatMap { snapshot.designs[$0] }
            let result = try stageArtifact(title: surface.title, values: surface.state, definition: WorkDefinition(surface: surface),
                design: WorkDesign(markup: surface.markup, card: surface.apiData?.card, preset: surface.preset),
                goalID: goalID, replacing: id, source: nil, evidence: nil, file: file)
            let views = try prepare(result)
            guard views.contains(where: { $0.artifacts.contains(result) }) else { throw PipelineFailure.targetUnavailable }
            if let prior, let priorDesign, prior.native == nil, prior.definition.apiData == nil,
               surface.apiData == nil, let destination = views.first(where: { $0.layout == .single && $0.selected == result }),
               let original = snapshot.views[destination.id], original.layout == .single, original.selected == result,
               var version = LocalCardVersion(view: original, artifact: prior, design: priorDesign) {
                version.preserveData(from: prior, replacingWith: surface)
                var next = priorDesign
                next.recordVersion(version)
                snapshot.designs[result]?.previousLocalVersion = next.previousLocalVersion
                snapshot.designs[result]?.earlierLocalVersions = next.earlierLocalVersions
            }
            try stageViews(views)
            return (result, views)
        }
    }

    private func preservesInput(_ candidate:WorkArtifact) -> Bool {
        guard let prior = snapshot.artifacts[candidate.id], let key = prior.definition.boundInputKey else { return true }
        return candidate.definition.boundInputKey == key && candidate.definition.privateState == true &&
            !candidate.definition.fields.contains(key) && candidate.values[key] == prior.values[key]
    }

    private func stageArtifact(title: String, values: [String: String], definition: WorkDefinition, design: WorkDesign,
                               goalID: UUID?, replacing id: UUID?, source: String?, evidence: Data?, file: WorkFile?) throws -> UUID {
        let id = id ?? UUID()
        let prior = snapshot.artifacts[id]
        var artifact = WorkArtifact(id: id, goalID: goalID ?? prior?.goalID, title: title, values: values,
                                    definition: definition, source: source, evidence: evidence, file: file)
        if design.markup?.program != nil { artifact.definition.privateState = true }
        guard preservesInput(artifact) else { throw PipelineFailure.targetUnavailable }
        artifact.revision = (prior?.revision ?? 0) + 1
        artifact.runtimeState = prior?.runtimeState
        try artifact.installRuntimeAccess()
        artifact.protectedInputs = prior?.protectedInputs
        if let prior { artifact.inheritHistory(from: prior) }
        if let prior, let saved = prior.workflowOutput {
            artifact.workflowOutput = saved
            artifact.outputPredatesWorkflow = prior.outputPredatesWorkflow == true
                || definition.actions.compactMap(\.workflow) != prior.definition.actions.compactMap(\.workflow)
        }
        if let spec = definition.journal {
            if let prior, let previousSpec = prior.definition.journal, previousSpec.valueKey == spec.valueKey,
                previousSpec.scope == spec.scope {
                artifact.journalHistory = prior.journalHistory
                artifact.values[spec.valueKey] = prior.values[spec.valueKey]
            }
            artifact.rollJournal(to: Date())
        }
        guard CardProgram.fits(artifact.values) else { throw AppError.message("Project storage exceeded.") }
        snapshot.artifacts[id] = artifact
        runtimeChange?(id)
        snapshot.designs[id] = design
        if let goalID, snapshot.goals[goalID]?.results.contains(id) == false { snapshot.goals[goalID]?.results.append(id) }
        return id
    }
    func link(_ id: UUID, to goalID: UUID) {
        guard snapshot.artifacts[id] != nil, snapshot.goals[goalID] != nil,
            snapshot.goals[goalID]?.results.contains(id) == false else { return }
        snapshot.goals[goalID]?.results.append(id)
    }
    func artifact(_ id: UUID) -> WorkArtifact? { snapshot.artifacts[id] }
    func view(_ id: UUID) -> WorkView? { snapshot.views[id] }
    func hasOpenView(for artifact: UUID) -> Bool {
        snapshot.views.values.contains { $0.closed != true && $0.artifacts.contains(artifact) }
    }
    func design(_ id: UUID) -> WorkDesign? { snapshot.designs[id] }
    func reviseSource(_ artifact: WorkArtifact, design: WorkDesign, view: WorkView, expecting revision: Int) throws {
        guard artifact.native != nil || CardProgram.fits(artifact.values) else { throw AppError.message("Project storage exceeded.") }
        guard preservesInput(artifact), snapshot.artifacts[artifact.id]?.revision == revision,
            let current = snapshot.views[view.id], current.selected == artifact.id, current.closed != true else {
            throw AppError.message("This card changed before the edit could be saved.")
        }
        var installed = artifact
        try installed.installRuntimeAccess()
        try commit(publishing: true) {
            snapshot.artifacts[artifact.id] = installed
            runtimeChange?(artifact.id)
            snapshot.designs[artifact.id] = design
            try stageViews([view])
        }
    }
    func putView(_ view: WorkView) throws { try putViews([view]) }
    func putViews(_ views: [WorkView]) throws { try commit(publishing: true) { try stageViews(views) } }

    private func stageViews(_ views: [WorkView]) throws {
        guard !views.isEmpty, Set(views.map(\.id)).count == views.count else { throw PipelineFailure.targetUnavailable }
        for view in views {
            guard snapshot.trash?[view.id] == nil, !view.artifacts.isEmpty, view.artifacts.allSatisfy({ snapshot.artifacts[$0] != nil }),
                view.artifacts.contains(view.selected), Set(view.artifacts).count == view.artifacts.count else {
                throw AppError.message("Choose retained results for this view.")
            }
            snapshot.views[view.id] = view
        }
    }
    func hideView(_ id: UUID) { snapshot.views[id]?.hidden = true; save() }
    func showView(_ id: UUID) {
        guard snapshot.views[id]?.resourceOnly != true else { return }
        snapshot.views[id]?.hidden = false
        snapshot.views[id]?.closed = nil
        save()
    }
    func closeView(_ id: UUID) {
        do { try closeProject(id) } catch { recoveryNeeded = true }
    }

    func closeProject(_ id: UUID, context: SideTask? = nil) throws {
        guard let view = snapshot.views[id], view.closed != true else { return }
        try commit {
            if let context, context.kind == .workspace { snapshot.views[id]?.context = WorkViewContext(context) }
            snapshot.views[id]?.hidden = true
            snapshot.views[id]?.closed = true
            let now = Date()
            for result in view.artifacts where !hasOpenView(for: result) {
                snapshot.artifacts[result]?.prepareForClose(at: now, allowBackground:true)
                snapshot.artifacts[result]?.revision += 1
            }
        }
    }
    func removeView(_ id: UUID) {
        guard !InstalledProject.ids.contains(id) else { return }
        snapshot.views[id] = nil
        save()
    }

    func deleteHistory(_ ids: Set<UUID>, removing artifacts: Set<UUID>, recycling entries: [TrashedTask],
                       pausing inactive: Set<UUID> = []) throws {
        let protected = InstalledProject.ids.subtracting(InstalledProject.removed(in:defaults))
        guard protected.isDisjoint(with: ids), protected.isDisjoint(with: entries.map(\.id)),
              artifacts.isDisjoint(with: protected.compactMap(view).flatMap(\.artifacts)) else {
            throw AppError.message("Delete built-in cards from the card library.")
        }
        try commit {
            for id in inactive {
                snapshot.artifacts[id]?.prepareForClose(at: Date())
                snapshot.artifacts[id]?.revision += 1
            }
            for entry in entries {
                guard snapshot.trash?[entry.id] == nil else { throw PipelineFailure.targetUnavailable }
                if snapshot.trash == nil { snapshot.trash = [:] }
                snapshot.trash?[entry.id] = entry
            }
            let retained = Set((snapshot.trash ?? [:]).values.flatMap(\.results))
            for id in artifacts.intersection(retained) {
                guard var item = snapshot.artifacts[id] else { throw PipelineFailure.targetUnavailable }
                item.prepareForClose(at: Date())
                item.runtimeState?.access = nil
                if snapshot.recycledResults == nil { snapshot.recycledResults = [:] }
                let saved = TrashedResult(artifact: item, design: snapshot.designs[id])
                snapshot.recycledResults?[id] = saved
            }
            removeActiveHistory(ids, removing: artifacts)
        }
    }

    func restoreFromTrash(_ id: UUID) throws {
        try commit {
            guard let entry = snapshot.trash?.removeValue(forKey: id),
                  snapshot.views[id] == nil || snapshot.views[id]?.resourceOnly == true else {
                throw PipelineFailure.targetUnavailable
            }
            for result in entry.results where snapshot.artifacts[result] == nil {
                guard let saved = snapshot.recycledResults?.removeValue(forKey: result) else {
                    throw PipelineFailure.targetUnavailable
                }
                var artifact = saved.artifact
                artifact.prepareForClose(at: entry.date)
                snapshot.artifacts[result] = artifact
                snapshot.designs[result] = saved.design
                if let owner = saved.artifact.native, owner.id != id, snapshot.views[owner.id] == nil {
                    snapshot.views[owner.id] = WorkView(id:owner.id, artifacts:[result], selected:result,
                        layout:.single, title:owner.title, hidden:true, closed:true, resourceOnly:true)
                }
            }
            if var view = entry.view {
                view.closed = true
                view.hidden = true
                try stageViews([view])
            }
            for var goal in entry.goals {
                if goal.status == .running { goal.status = .partial }
                snapshot.goals[goal.id] = goal
            }
            for var attempt in entry.attempts {
                if attempt.finished == nil { attempt.finished = entry.date }
                snapshot.attempts[attempt.id] = attempt
            }
        }
    }

    func purgeTrash(_ entries: [UUID: Date], attachments: [LocalAttachment]) throws {
        guard InstalledProject.ids.isDisjoint(with: entries.keys) else { throw PipelineFailure.targetUnavailable }
        guard unreadable["trash"] == nil else { throw CocoaError(.fileReadCorruptFile) }
        var accounts = [String]()
        try commit {
            var results = Set<UUID>()
            for (id, date) in entries {
                guard let item = snapshot.trash?[id], item.date == date else { throw PipelineFailure.targetUnavailable }
                results.formUnion(item.results)
                snapshot.trash?[id] = nil
            }
            results.subtract((snapshot.trash ?? [:]).values.flatMap(\.results))
            accounts = results.compactMap { id in
                snapshot.recycledResults?[id]?.artifact.cardConnection?.privateAccount(for: id)
            }
            let outputs = results.compactMap { snapshot.recycledResults?.removeValue(forKey: $0)?.artifact.workflowOutput }
            for file in attachments + outputs {
                if snapshot.discardedFiles == nil { snapshot.discardedFiles = [:] }
                snapshot.discardedFiles?[file.id] = file
            }
        }
        for account in accounts { try SecretStore.serviceCredentials.save("", account: account) }
    }

    func completeFileRemoval() throws {
        try commit { snapshot.discardedFiles = nil }
    }

    func clearTrashedMessages(_ id: UUID?) throws {
        let entries = (snapshot.trash ?? [:]).values.filter { (id == nil || id == $0.id) && !$0.messages.isEmpty }
        guard !entries.isEmpty else { return }
        try commit {
            for entry in entries {
                if entry.task == nil && entry.view == nil && entry.goals.isEmpty {
                    snapshot.trash?[entry.id] = nil
                } else { snapshot.trash?[entry.id]?.messages = [] }
            }
        }
    }

    private func removeActiveHistory(_ ids: Set<UUID>, removing artifacts: Set<UUID>) {
        for id in ids {
            if let view = snapshot.views[id], !artifacts.contains(view.selected),
                snapshot.artifacts[view.selected]?.native?.id == id {
                snapshot.views[id]?.resourceOnly = true
                snapshot.views[id]?.closed = true
                snapshot.views[id]?.hidden = true
            } else {
                snapshot.views[id] = nil
            }
        }
        for id in artifacts {
            snapshot.artifacts[id] = nil
            runtimeChange?(id)
            snapshot.designs[id] = nil
        }
        let deletedGoals = snapshot.goals.values.filter { goal in
            goal.taskID.map(ids.contains) == true ||
                (!goal.results.isEmpty && goal.results.allSatisfy(artifacts.contains) && goal.taskID == nil)
        }.map(\.id)
        for id in deletedGoals { snapshot.goals[id] = nil }
        let retired = Set(deletedGoals)
        snapshot.attempts = snapshot.attempts.filter { !retired.contains($0.value.goalID) }
        for id in snapshot.goals.keys { snapshot.goals[id]?.results.removeAll(where: artifacts.contains) }
        for (id, artifact) in snapshot.artifacts where artifact.goalID.map(retired.contains) == true {
            snapshot.artifacts[id]?.goalID = nil
        }
    }
    @discardableResult
    func update(_ id: UUID, expecting revision: Int, persist: Bool = true, advanceRevision: Bool = true, _ mutate: (inout WorkArtifact) -> Void) -> Bool {
        guard var artifact = snapshot.artifacts[id], artifact.revision == revision else { return false }
        mutate(&artifact)
        guard preservesInput(artifact) else { return false }
        guard artifact.native != nil || CardProgram.fits(artifact.values) else { return false }
        if advanceRevision { artifact.revision += 1 }
        if !persist {
            if !advanceRevision, artifact.definition.runtime != nil, beforeLiveSamples[id] == nil,
               let prior = snapshot.artifacts[id], prior.values != artifact.values {
                beforeLiveSamples[id] = prior.values
            }
            stageUpdate(artifact)
            return true
        }
        do {
            try commit { stageUpdate(artifact) }
            return true
        } catch {
            recoveryNeeded = true
            return false
        }
    }

    private func stageUpdate(_ artifact: WorkArtifact) {
        snapshot.artifacts[artifact.id] = artifact
        runtimeChange?(artifact.id)
        for viewID in snapshot.views.keys {
            guard let view = snapshot.views[viewID], view.selected == artifact.id, let draft = view.draftInputs,
                draft.allSatisfy({ artifact.values[$0.key] == $0.value }) else { continue }
            snapshot.views[viewID]?.draftInputs = nil
            snapshot.views[viewID]?.inputIssue = nil
        }
    }
    func saveAppChanges(_ changes: [String:String], surface: TaskSurface, view: WorkView, item: WorkArtifact) throws {
        guard let app = surface.markup.program, let current = self.view(view.id), current.closed != true,
              current.selected == item.id, (current.markup ?? design(item.id)?.markup)?.program == app,
              changes.keys.allSatisfy({ item.values[$0] != nil && !surface.hostOutputKeys.contains($0) &&
                                        $0 != snapshot.artifacts[item.id]?.definition.boundInputKey }),
              CardProgram.fits(item.values.merging(changes) { _,new in new }) else {
            throw AppError.message("Save declared local values only, within the card storage budget.")
        }
        try commit {
            guard update(item.id,expecting:item.revision,persist:false,{ $0.values.merge(changes) { _,new in new } })
            else { throw PipelineFailure.targetUnavailable }
        }
        let previous = appEditRevisions[item.id]
        let start = previous.flatMap { $0.upperBound == item.revision ? $0.lowerBound : nil } ?? item.revision
        appEditRevisions[item.id] = start...(item.revision + 1)
    }

    func completionRevision(for pending: WorkArtifact) -> Int? {
        completionRevision(for:pending.id, since:pending.revision)
    }

    // Only saveAppChanges extends this uninterrupted range. A program or host write breaks it.
    func onlyAppSaves(_ id: UUID, from expected: Int, through revision: Int) -> Bool {
        guard expected < revision, let edits = appEditRevisions[id], edits.upperBound == revision else { return false }
        return edits.contains(expected)
    }

    func completionRevision(for id: UUID, since expected: Int) -> Int? {
        guard let current = artifact(id) else { return nil }
        if current.revision == expected { return expected }
        guard onlyAppSaves(id, from: expected, through: current.revision) else { return nil }
        return current.revision
    }

    func publishCollection(_ task: SideTask, goalID: UUID?) throws -> WorkView {
        try commit(publishing:true) {
            guard task.isFileCollection else { throw PipelineFailure.targetUnavailable }
            let id = syncNative(task,goalID:goalID)
            guard let view = view(task.id), view.selected == id, view.layout == .single,
                  view.closed != true, artifact(id)?.native?.gallery == task.gallery else {
                throw PipelineFailure.targetUnavailable
            }
            return view
        }
    }

    func syncNative(_ task: SideTask, goalID: UUID?) -> UUID {
        let existing = snapshot.artifacts.values.first { $0.native?.id == task.id }
        let id = existing?.id ?? UUID()
        var resource = task
        resource.artifactIDs = nil
        resource.hidden = false
        resource.markup = nil
        if resource.usesMusicCard, resource.plan?.hasMediaControls != true {
            resource.plan = BuiltinCards.music(observation: ["hasMedia": true])
        }
        let nativeMarkup = resource.plan?.markup
        resource.plan?.markup = nil
        var artifact = existing ?? WorkArtifact(id:id,goalID:goalID,title:task.title,values:task.state,definition:WorkDefinition())
        artifact.title = task.title
        artifact.values = task.state
        artifact.native = resource
        if resource.isFileCollection {
            artifact.definition.fileView = resource.gallery
            if let existing, existing.native?.gallery != resource.gallery {
                artifact.revision += 1
                artifact.checked = Date()
            }
        }
        artifact.source = task.sourceURL
        artifact.status = task.status
        artifact.definition.actions = resource.allowedActions.subtracting(["expand","dismiss","source","calendar"]).sorted().map {
            TaskSurfaceAction(id:$0,kind:.resource,operation:$0)
        }
        snapshot.artifacts[id] = artifact
        if existing?.values != artifact.values { runtimeChange?(id) }
        if task.kind == .web, let markup = nativeMarkup {
            snapshot.designs[id] = WorkDesign(markup: markup)
        } else if task.kind == .web, let existing, existing.source != task.sourceURL {
            snapshot.designs[id] = WorkDesign()
        } else if snapshot.designs[id] == nil {
            snapshot.designs[id] = WorkDesign(markup: task.markup ?? task.plan?.markup)
        }
        if var view = snapshot.views[task.id] {
            view.hidden = view.closed == true || task.hidden
            snapshot.views[task.id] = view
        }
        else { snapshot.views[task.id] = WorkView(id:task.id,artifacts:[id],selected:id,layout:.single,title:task.title,hidden:task.hidden) }
        if let goalID, snapshot.goals[goalID]?.results.contains(id) == false { snapshot.goals[goalID]?.results.append(id) }
        return id
    }
}

extension WorkDefinition {
    init(surface: TaskSurface) {
        fields = surface.fields
        actions = surface.actions
        checks = surface.checks
        onCreate = surface.onCreate
        apiData = surface.apiData
        apiData?.card = nil
        apiData?.customLayout = nil
        runtime = surface.runtime
        journal = surface.journal
        attachmentTray = surface.attachmentTray
        fileView = surface.fileView
        boundInputKey = surface.boundInputKey
        privateState = surface.markup.program != nil ? true : surface.privateState
    }
}

@MainActor
extension AppModel {
    func retainWorkResult(title: String, values: [String: String], spec: APIDataSpec, markup: CardMarkup? = nil, replacing destination: UUID? = nil, sample: APIDataService.Sample? = nil, intermediate: Bool = false) throws -> UUID {
        var definition = spec
        definition.card = nil
        definition.customLayout = nil
        let id = try work.retain(title: title, values: values,
            definition: WorkDefinition(fields: spec.inputControls.map(\.key), actions: spec.workActions, apiData: definition),
            design: WorkDesign(markup: markup, card: spec.card), goalID: RequestRun.current?.goalID,
            replacing: destination, source: try? spec.requestURL().absoluteString, evidence: sample.flatMap { try? JSONSerialization.data(withJSONObject:$0.response,options:.fragmentsAllowed) })
        RequestRun.current?.retainResult(id, needsView:!intermediate)
        return id
    }
}

extension APIDataSpec {
    var workActions: [TaskSurfaceAction] {
        var actions = [TaskSurfaceAction(id:"refreshData",kind:.remote,operation:"refresh"),
                       TaskSurfaceAction(id:"updateData",kind:.remote,operation:"update")]
        if supportsCurrencySwap { actions.append(.init(id:"swapCurrencies",kind:.remote,operation:"swap")) }
        if refreshSeconds != nil { actions.append(.init(id:"stopUpdates",kind:.resource,operation:"stop")) }
        return actions
    }
}

extension WorkRepository {
    func program(_ token:String) -> ProgramLibrary? {
        guard let entry = snapshot.programs?.values.first(where:{ $0.token == token }),
              let latest = entry.history.last, latest.digest == SavedMethod.digest(latest.code) else { return nil }
        return entry
    }

    func requirePrograms(_ versions:Set<String>) throws {
        guard versions.allSatisfy({ program($0) != nil }) else {
            throw ToolArgumentError(path:"$.code",issue:"The program changed. Inspect its current version and bind it again.")
        }
    }

    func storeProgram(_ entry:ProgramLibrary?, id:UUID, replacing token:String?) throws {
        guard snapshot.programs?[id]?.token == token else { throw PipelineFailure.targetUnavailable }
        try commit {
            if snapshot.programs == nil { snapshot.programs = [:] }
            snapshot.programs?[id] = entry
        }
        ToolExecutionScope.current?.effectStarted = true
        guard let data = defaults.data(forKey:storageKey), let stored = try? decoder.decode(Snapshot.self,from:data),
              stored.programs?[id] == entry else { throw EffectUnconfirmed() }
    }
}
