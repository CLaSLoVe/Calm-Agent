import AppKit
import Combine

@MainActor
final class PredictionEngine {
    private unowned let model: AppModel
    private var observers = Set<AnyCancellable>()
    private var invocation: LauncherContext? { model.barContext.observation }
    private let selectionObserver = SelectionObserver()
    private var observation: Task<Void, Never>?
    private var warm: Warm?
    private var completed = [Warm]()
    private var lastRequests = [TimeInterval]()
    private var suspended = false
    private struct PredictionKey: Equatable {
        let scene: Context
        let promptFingerprint: String
        let endpoint: Endpoint
        let account: String

        init(_ scene: Context, _ request: DraftCompletion, _ connection: ModelConnection) {
            self.scene = scene
            var data = request.metadata
            data["minute"] = nil
            if let events = data["events"] as? [[String:Any]] {
                data["events"] = events.map { $0.filter { $0.key != "secondsAgo" } }
            }
            promptFingerprint = CommandPredictions.fingerprint(JSONText.encode(data))
            endpoint = connection.endpoint
            account = connection.keyAccount
        }
    }

    private struct Warm {
        let key: PredictionKey
        let started: TimeInterval
        let task: Task<[PredictionAdvice], Error>
    }
    private var recent: [(category: String, source: String?, date: Date)] = []
    private var interactedSource: UUID?
    var sourceInUse: Bool {
        guard let interactedSource else { return false }
        return model.currentReadingSource?.id == interactedSource
    }
    private var recentCard: (id: UUID, until: Date)?
    private var generation: Task<Void, Never>?
    private var ticket: UUID?
    private var frozen = false
    private(set) var hasInline = false
    private struct Proposal {
        let text: String
        let advice: PredictionAdvice
        let target: Target?
        let context: CommandSnapshot
    }

    private var results: [Proposal] = []
    private var displayed: [Proposal] = []
    #if DEBUG
    var predictionDate: Date?
    var allowSyntheticCloudCheck = false
    var predictionFixture: ((DraftCompletion) -> [PredictionAdvice])?
    var completionFixture: ((String) async -> [PredictionAdvice])?
    func waitForPrediction() async { await generation?.value }
    func waitForAnticipation() async { _ = try? await warm?.task.value }
    var warmRequests: Int { lastRequests.count }
    private(set) var reused = 0
    #endif
    private var snapshot: Context?
    private var accepted: Proposal?
    private struct Origin {
        let scene: Context
        let command: CommandSnapshot
    }
    private struct Session: Identifiable {
        let id = UUID()
        let text: String
        let origin: Origin
        let edited: Date
    }

    private var pinned: Origin?
    private var saved: [Session] = []
    var acceptedContext: CommandSnapshot? { accepted?.context ?? pinned?.command }

    func submissionContext(forced: Bool) -> CommandSnapshot? {
        guard let material = acceptedContext else { return nil }
        let current = CommandSnapshot(model, owner: nil, forced: forced, material: material)
        guard let accepted, !forced else { return current }
        return current.bound(to: accepted.target?.id, source: accepted.advice.source)
    }
    var acceptedAdvice: PredictionAdvice? { accepted?.advice }
    var acceptedTarget: UUID? { accepted?.target?.id }
    var externalResource: LauncherContext.Resource? {
        externalContextEnabled && !sourceInUse && model.commandSessionActive ? invocation?.resource : nil
    }
    var capturedDocumentType: String? { externalContextEnabled ? invocation?.documentType : nil }
    var capturedFocus: [String: String]? { externalContextEnabled ? invocation?.focus?.metadata : nil }
    private static let disabledKey = "commandLearningDisabled"
    private static let removedKey = "removedCommandSuggestions.v1"
    private static let feedbackKey = "generatedCommandUsage.v1"
    private static let dismissedKey = "dismissedSuggestionCategories.v1"
    private static let ignoredKey = "ignoredSuggestionCategories.v1"
    private static let durationsKey = "recentCountdownMinutes.v1"
    private var exposure: (category: PredictionAdvice.Category, start: TimeInterval)?

    private struct Target: Equatable {
        let id: UUID
        var control: String?
        let replyTo: UUID?
        let name: String
        let category: String
        var signature: String?
    }

    private struct Context: Equatable {
        let application: String?
        let focusedTask: UUID?
        let documentType: String?
        let focus: LauncherContext.Focus?
        let resource: LauncherContext.Resource?
        let source: String?
        let selection: String?
        let selectionIDs: [UUID]
        let window: String?
        let lastEvent: Date?
        let rowCount: Int
        let shareText: Bool
        let recent: [String]
        let chinese: Bool
        let profile: String
        let objects: [Target]
        let activityStates: [String: [String: Int]]

        var hasObservation: Bool {
            selection != nil || resource != nil || source != nil || focusedTask != nil || focus != nil
        }
    }

    init(model: AppModel) { self.model = model }

    var enabled: Bool {
        get { !model.preferences.bool(forKey: Self.disabledKey) }
        set {
            guard enabled != newValue else { return }
            model.preferences.set(!newValue, forKey: Self.disabledKey)
            invalidate()
            model.objectWillChange.send()
            if newValue { contextChanged() }
        }
    }

    #if DEBUG
    var useSelectionFixtures = false
    #endif
    var selectionAvailable: Bool {
        #if DEBUG
        if model.isLiveTest && useSelectionFixtures { return true }
        #endif
        return SelectionClient.enabled
    }

    var anticipate: Bool {
        get { selectionAvailable && model.preferences.bool(forKey: "anticipateWithSelection.v1") }
        set {
            guard selectionAvailable else { return }
            model.preferences.set(newValue, forKey: "anticipateWithSelection.v1")
            invalidate()
            model.objectWillChange.send()
        }
    }

    var canShareSelection: Bool {
        model.hasVerifiedModelKey && enabled && anticipate && cloudCompletionEnabled && model.settings.modelProvider == .gpt &&
            ModelProvider.provider(for: model.settings.mainConnection.endpoint) == .gpt
    }

    var cloudCompletionEnabled: Bool {
        get { model.preferences.bool(forKey: "allowOpenAIDraftCompletion") }
        set {
            model.preferences.set(newValue, forKey: "allowOpenAIDraftCompletion")
            invalidate()
            model.objectWillChange.send()
        }
    }

    var externalContextEnabled: Bool {
        get { selectionAvailable && model.preferences.bool(forKey: "launcherExternalContext") }
        set {
            guard selectionAvailable else { return }
            model.preferences.set(newValue, forKey: "launcherExternalContext")
            if !newValue { revokeMaterials() }
            invalidate()
            model.objectWillChange.send()
        }
    }

    static func sourceKey(_ browser: BrowserController) -> String {
        [browser.id.uuidString, String(browser.navigationGeneration), String(browser.currentURL?.hashValue ?? 0)].joined(separator: ".")
    }

    func recordActivity(_ category: String, source: String? = nil) {
        guard enabled, category != "other" else { return }
        recent.removeAll { Date().timeIntervalSince($0.date) > 300 }
        if recent.last?.category == category { recent.removeLast() }
        recent.append((category, source, Date()))
        recent = Array(recent.suffix(4))
    }

    struct Recovery: Identifiable {
        let id: UUID
        let preview: String
        let date: Date
    }

    var recoveries: [Recovery] {
        guard model.canSuggestCommands, model.command.isEmpty else { return [] }
        return saved.compactMap { session in
            guard session.origin.scene.profile == profile else { return nil }
            let preview = String(session.text.prefix(36)).replacingOccurrences(of: "\n", with: " ")
            return Recovery(id: session.id, preview: preview, date: session.edited)
        }
    }

    private var profile: String { model.settings.activeProfileID + model.settings.modelProvider.rawValue }

    func parkDraft() {
        guard !model.command.isEmpty else { return }
        let origin = pinned ?? Origin(scene: snapshot ?? context(model.commandApplication),
            command: accepted?.context ?? CommandSnapshot(model, owner: nil, forced: false))
        saved.insert(Session(text: model.command, origin: origin, edited: model.commandEditedAt), at: 0)
        saved = Array(saved.prefix(5))
    }

    func endDialogue() {
        if model.command.isEmpty { pinned = nil }
    }

    func revokeMaterials() {
        saved.removeAll()
        model.barContext.reset()
        dismissLauncher()
    }

    func recover(_ id: UUID) {
        guard model.canSuggestCommands, model.command.isEmpty, model.selectedCommandSuggestion == nil,
              let session = saved.first(where: { $0.id == id }), session.origin.scene.profile == profile else { return }
        freezeSuggestions()
        clearResults()
        saved.removeAll { $0.id == session.id }
        pinned = session.origin
        model.command = session.text
        model.commandFocusRequest += 1
    }

    func pauseSuggestions() {
        cancelDraft()
        clearResults()
        model.selectedCommandSuggestion = nil
    }

    func dismissLauncher() {
        model.retryHints[AppModel.globalAttachmentDraft] = nil
        pinned = nil
        cancelDraft()
        snapshot = nil
        frozen = false
        accepted = nil
        model.selectionConsent = nil
        clearResults()
    }

    func observationChanged() {
        guard model.canSuggestCommands, !frozen, accepted == nil, pinned == nil,
              model.selectedCommandSuggestion == nil else { return }
        model.prepareCommandPredictions(application: model.commandApplication)
    }

    func reset() {
        revokeMaterials()
        model.preferences.removeObject(forKey: "commandFeedback.v1")
        for key in [Self.feedbackKey, Self.dismissedKey, Self.ignoredKey, Self.durationsKey] {
            model.preferences.removeObject(forKey: key)
        }
        model.preferences.removeObject(forKey: Self.removedKey)
        invalidate()
    }

    private func invalidate() {
        discardAnticipation()
        pauseSuggestions()
        recent.removeAll()
        observeFront()
        if model.commandPanelVisible { model.prepareCommandPredictions(application: model.commandApplication) }
    }

    func start() {
        guard observers.isEmpty, !model.isLiveTest, !MemoryDatabase.runsChecks else { return }
        let workspace = NSWorkspace.shared
        selectionObserver.onChange = { [weak self] in self?.scheduleAnticipation() }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.screensDidWakeNotification] {
            workspace.notificationCenter.publisher(for: name).receive(on: DispatchQueue.main).sink { [weak self] note in
                guard let self else { return }
                self.suspended = [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                                  NSWorkspace.screensDidSleepNotification].contains(note.name)
                if self.suspended {
                    if self.model.commandPanelVisible && !self.model.commandThinking && !self.model.composerMarked {
                        self.model.hideCommandPanel(restoreFocus: false)
                    }
                }
                self.discardAnticipation()
                self.observeFront()
            }.store(in: &observers)
        }
        workspace.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .compactMap { ($0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] bundle in
                guard let self else { return }
                if bundle != Bundle.main.bundleIdentifier { self.leaveTask() }
                self.observeFront()
            }.store(in: &observers)
        Publishers.MergeMany([
            model.$webURL.map { _ in () }.eraseToAnyPublisher(),
            model.$webLoading.map { _ in () }.eraseToAnyPublisher(),
            model.$webExpanded.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$selectedTaskID.map { _ in () }.eraseToAnyPublisher(),
            model.$browserRevision.map { _ in () }.eraseToAnyPublisher(),
            model.$collapsed.map { _ in () }.eraseToAnyPublisher(),
            model.$settings.map { _ in () }.eraseToAnyPublisher(),
        ]).receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.contextChanged() }.store(in: &observers)
        observeFront()
        contextChanged()
    }

    private func discardAnticipation() {
        observation?.cancel()
        observation = nil
        warm?.task.cancel()
        warm = nil
        completed.removeAll()
    }

    private func observeFront() {
        guard !observers.isEmpty else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let listen = canShareSelection && !suspended && externalContextEnabled
        selectionObserver.watch(listen ? front?.processIdentifier : nil)
        scheduleAnticipation()
    }

    func scheduleAnticipation() {
        observation?.cancel()
        guard !observers.isEmpty, !suspended, canShareSelection, !model.commandSessionActive else { return }
        observation = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard let self, !self.model.commandSessionActive, self.canShareSelection, !self.suspended else { return }
            if self.sourceInUse, let browser = self.model.currentReadingSource {
                let key = Self.sourceKey(browser)
                let text = try? await browser.evaluate(LauncherContext.webSelection) as? String
                guard !Task.isCancelled, self.sourceInUse, self.model.currentReadingSource === browser,
                      key == Self.sourceKey(browser) else { return }
                self.precompute(application: nil, value: LauncherContext(title: nil, text: text, focus: nil))
            } else if self.activeCard != nil {
                self.precompute(application: nil, value: nil)
            } else if self.externalContextEnabled, let app = NSWorkspace.shared.frontmostApplication,
                      app.processIdentifier != getpid(), let bundle = app.bundleIdentifier {
                let pid = app.processIdentifier
                guard let result = try? await SelectionClient.capture(pid: pid) else { return }
                guard !Task.isCancelled, !app.isTerminated, self.externalContextEnabled,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                self.precompute(application: bundle, value: result)
            }
        }
    }

    func precompute(application: String?, value: LauncherContext?) {
        guard !model.commandSessionActive, canShareSelection, !suspended, !Task.isCancelled else { return }
        if model.settings.modelProvider == .gpt, model.settings.main.gptMode == .economy { return }
        let scene = context(application, observation: value, idle: true)
        guard scene.hasObservation else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lastRequests.removeAll { now - $0 >= 60 }
        guard lastRequests.count < 4 else { return }
        let request = request(for: scene, draft: "", observation: value)
        let connection = model.settings.mainConnection
        let key = PredictionKey(scene, request, connection)
        guard reusable(key) == nil else { return }
        warm?.task.cancel()
        lastRequests.append(now)
        let task = Task { @MainActor [weak self] () throws -> [PredictionAdvice] in
            try Task.checkCancellation()
            guard let self else { throw CancellationError() }
            defer {
                if !Task.isCancelled { self.warm = nil }
            }
            let items: [PredictionAdvice]
            #if DEBUG
            if self.model.isLiveTest && !self.allowSyntheticCloudCheck { items = self.predictionFixture?(request) ?? [] }
            else { items = try await request.cloud(connection).items }
            #else
            items = try await request.cloud(connection).items
            #endif
            try Task.checkCancellation()
            if let ready = self.warm, !items.isEmpty { self.remember(ready) }
            return items
        }
        warm = Warm(key: key, started: now, task: task)
    }

    private func remember(_ prediction: Warm) {
        completed.removeAll { $0.key == prediction.key }
        completed.append(prediction)
        if completed.count > 4 { completed.removeFirst() }
    }

    private func reusable(_ key: PredictionKey) -> Task<[PredictionAdvice], Error>? {
        let now = ProcessInfo.processInfo.systemUptime
        completed.removeAll { now - $0.started >= 90 }
        if let warm, warm.key == key, now - warm.started < 90 { return warm.task }
        return completed.first { $0.key == key }?.task
    }

    func leaveTask() {
        if model.suspendedBar != nil || model.commandThinking || model.hasUnfinishedBar {
            pauseSuggestions()
        } else {
            model.barContext.reset()
            dismissLauncher()
        }
        recentCard = nil
        interactedSource = nil
        contextChanged()
    }

    func cardInteracted(_ id: UUID) {
        recentCard = (id, Date().addingTimeInterval(120))
        interactedSource = (model.floatingWindows.activeSourceID == id || (model.showingWeb && model.selectedTaskID == id)) ? id : nil
        contextChanged()
    }

    private var activeCard: SideTask? {
        guard let recentCard, recentCard.until > Date() else { return nil }
        let id = recentCard.id
        let visible = model.detachedIDs.contains(id) ? model.floatingWindows.panel(for: id)?.isVisible == true
            : !model.collapsed && !model.taskShelfVisible && model.selectedTaskID == id
        return visible ? model.sideTasks.first { $0.id == id && !$0.hidden } : nil
    }

    func sourceInteracted() {
        recentCard = nil
        interactedSource = model.floatingWindows.activeSourceID ?? (model.showingWeb ? model.selectedTaskID : nil)
        contextChanged()
    }

    private func context(_ application: String?) -> Context {
        context(application, observation: invocation, idle: model.command.isEmpty)
    }

    private func context(_ application: String?, observation: LauncherContext?, idle: Bool) -> Context {
        let source = sourceInUse ? model.currentReadingSource.map(Self.sourceKey) : nil
        let focusedTask = source != nil ? interactedSource : activeCard?.id
        var objects = [Target]()
        for task in model.sideTasks where !task.hidden && !task.finished && task.terminalLabel == nil {
            if idle && task.id != focusedTask { continue }
            if let reading = task.reading {
                guard reading.phase == .complete else { continue }
                objects.append(Target(id: task.id, control: nil, replyTo: reading.messageID,
                    name: "", category: reading.intent.rawValue))
                continue
            }
            guard task.codexWorkspaceID == nil, task.kind != .result, model.work.view(task.id)?.resourceOnly != true else { continue }
            let timer = task.kind == .timer && task.timerToolLauncher != true
            let player = reachablePlayer(task)
            let resume = timer ? task.deadline == nil : !task.playing
            let category = task.scratchpad?.card.rawValue ?? task.taskSurface?.preset ?? task.kind.rawValue
            objects.append(Target(id: task.id, control: timer || player ? (resume ? "resume" : "pause") : "continueTask",
                replyTo: nil, name: task.title, category: player ? "player" : category,
                signature: PreparedRequest.signature(task.id, model: model)))
        }
        let lastEvent = idle ? model.taskEvents.last(where: { $0.task == focusedTask }) : model.taskEvents.last
        return Context(application: focusedTask == nil ? application : nil, focusedTask: focusedTask,
            documentType: observation?.documentType, focus: observation?.focus, resource: externalContextEnabled && !sourceInUse ? observation?.resource : nil, source: source,
            selection: (model.commandSessionActive ? model.barContext.selectionObservation : observation?.selection)?.fingerprint,
            selectionIDs: model.commandSessionActive ? model.barContext.selections.identities : [],
            window: observation?.window, lastEvent: lastEvent?.date,
            rowCount: model.settings.commandSuggestionRowCount, shareText: canShareSelection,
            recent: recent.filter { event in
                guard Date().timeIntervalSince(event.date) < 300 else { return false }
                return (event.source == nil && !idle) || (source != nil && event.source == source)
            }.map(\.category), chinese: model.settings.commandBarLanguage.usesChinese(),
            profile: profile, objects: objects,
            activityStates: idle ? activityStates() : [:])
    }

    private func activityStates() -> [String: [String: Int]] {
        var states: [String: [String: Int]] = ["running": [:], "paused": [:], "open": [:]]
        for task in model.sideTasks where !task.finished && task.terminalLabel == nil && task.timerToolLauncher != true {
            let kind = TaskHabits.category(task)
            let state: String
            if task.isMediaTask && (task.playing || task.hasMedia) {
                state = task.playing ? "running" : "paused"
            } else if task.kind == .timer && (task.deadline != nil || task.pausedSeconds != nil) {
                state = task.deadline != nil ? "running" : "paused"
            } else if !task.hidden { state = "open" }
            else { continue }
            states[state, default: [:]][kind, default: 0] += 1
        }
        return states
    }

    func recordTimerDuration(_ seconds: Double) {
        guard enabled, seconds.isFinite, (60...86400).contains(seconds) else { return }
        var minutes = model.preferences.array(forKey: Self.durationsKey) as? [Int] ?? []
        minutes.append(Int((seconds / 60).rounded()))
        model.preferences.set(Array(minutes.suffix(16)), forKey: Self.durationsKey)
    }

    var selectionSource: TaskSource? {
        pinned?.command.sources[.selection] ?? model.barContext.selection
    }

    func containsSelection(_ id: UUID) -> Bool {
        [selectionSource, model.barContext.currentSelection, acceptedContext?.sources[.selection]]
            .contains { $0?.selectionID == id }
    }
    var selectionCategory: String? { selectionSource == nil ? nil : model.barContext.selectionObservation?.category }
    var recentActivityCategories: [String] { context(model.commandApplication).recent }
    var activeCardID: UUID? { activeCard?.id }

    func contextChanged() {
        if !model.commandSessionActive {
            if !canShareSelection { discardAnticipation(); selectionObserver.watch(nil) }
            else if sourceInUse || activeCard != nil { scheduleAnticipation() }
            return
        }
        guard model.canSuggestCommands, !frozen, accepted == nil, let snapshot,
              context(model.commandApplication) != snapshot else { return }
        model.prepareCommandPredictions(application: model.commandApplication)
    }

    func prepare(application: String?) {
        guard accepted == nil, pinned == nil else { return }
        cancelDraft()
        frozen = false
        accepted = nil
        snapshot = context(application)
        clearResults()
    }

    private func clearResults(keepRows: Bool = false) {
        exposure = nil
        results.removeAll()
        displayed.removeAll()
        if model.updatingSuggestions != keepRows { model.updatingSuggestions = keepRows }
        if keepRows { return }
        hasInline = false
        if !model.commandSuggestions.isEmpty { model.commandSuggestions = [] }
    }

    private func cancelDraft() {
        generation?.cancel()
        generation = nil
        ticket = nil
    }

    func freezeSuggestions() {
        guard !model.updatingSuggestions else { return }
        frozen = true
        cancelDraft()
    }

    private func request(for scene: Context, draft: String, observation: LauncherContext?) -> DraftCompletion {
        #if DEBUG
        let now = predictionDate ?? Date()
        #else
        let now = Date()
        #endif
        let localTime = Calendar.current.dateComponents([.weekday, .hour, .minute], from: now)
        var data: [String: Any] = [
            "language": scene.chinese ? "zh" : "en", "page": scene.source != nil,
            "recent": scene.recent, "hour": localTime.hour ?? 0, "minute": localTime.minute ?? 0,
            "weekday": localTime.weekday ?? 0
        ]
        if externalContextEnabled {
            data["app"] = scene.application
            data["documentType"] = scene.documentType
            data["focus"] = scene.focus?.metadata
        }
        data["invocation"] = draft.isEmpty ? "launch" : "typing"
        let prefs = model.preferences
        let usage = prefs.dictionary(forKey: Self.feedbackKey) ?? [:]
        if draft.isEmpty {
            data["activityStates"] = scene.activityStates
            data["capabilities"] = [
                "services": ["music playback", "focus or break timer", "calendar", "writing", "planning", "web search"],
                "interactiveTools": InstalledProject.available(in:model.preferences).map(\.title)
            ]
            let band = (localTime.hour ?? 0) / 6
            data["habits"] = model.taskRanking.habits.categories.mapValues { entry in
                let decay = entry.decay(at: now)
                return ["overall": (entry.value * decay).rounded(),
                        "thisTimeOfDay": ((entry.hours[band] ?? 0) * decay).rounded()]
            }
            let minutes = prefs.array(forKey: Self.durationsKey) as? [Int] ?? []
            data["timerMinutes"] = Dictionary(grouping: minutes, by: { String($0) }).mapValues(\.count)
            data["feedback"] = ["accepted": usage,
                                "dismissed": prefs.dictionary(forKey: Self.dismissedKey) ?? [:],
                                "ignored": prefs.dictionary(forKey: Self.ignoredKey) ?? [:]]
        } else { data["usage"] = usage }
        let visible = model.sideTasks.filter {
            !$0.hidden && !$0.finished && (!draft.isEmpty || $0.id == scene.focusedTask)
        }
        data["activities"] = visible.prefix(10).map { task in
            ["kind": task.reading?.intent.rawValue ?? (task.isMediaTask ? "media" : task.kind.rawValue),
             "state": model.taskActivity(task)?.contextLabel ?? task.reading?.phase.rawValue ?? "idle",
             "active": task.id == scene.focusedTask ? "yes" : "no"]
        }
        data["events"] = model.taskEvents.suffix(8).compactMap { event -> [String: Any]? in
            let age = now.timeIntervalSince(event.date)
            guard age < 300, let task = visible.first(where: { $0.id == event.task }) else { return nil }
            return ["kind": task.reading?.intent.rawValue ?? task.kind.rawValue, "event": event.event, "secondsAgo": Int(age)]
        }
        if !scene.selectionIDs.isEmpty {
            data["selectionCandidates"] = model.barContext.selections.metadata(share: scene.shareText, external: externalContextEnabled)
        } else if let selection = model.commandSessionActive ? model.barContext.selectionObservation : observation?.selection {
            var details = ["language": selection.language, "length": selection.length]
            if scene.shareText && (scene.source != nil || externalContextEnabled) {
                details["text"] = String(selection.text.prefix(1200))
            }
            data["selection"] = details
        }
        data["availableSources"] = [scene.selection == nil ? nil : "selection",
            scene.source == nil ? nil : "page", scene.resource?.input.rawValue].compactMap { $0 }
        data["targets"] = scene.objects.enumerated().map { index, object in
            var descriptor = ["id": "t" + String(index), "kind": object.category, "action": object.control ?? "followUp",
                "active": object.id == scene.focusedTask ? "yes" : "no"]
            if object.signature != nil { descriptor["continuation"] = "continueTask" }
            if CommandPredictions.mayLearn(object.name) { descriptor["title"] = String(object.name.prefix(72)) }
            return descriptor
        }
        return DraftCompletion(draft: draft, metadata: data, count: model.settings.commandSuggestionRowCount + 1)
    }

    func predictDraft(retrying: Bool = false) {
        cancelDraft()
        let draft = model.command
        if let accepted, draft == accepted.text { return }
        if draft.isEmpty {
            if model.dialogueTurns.isEmpty { pinned = nil }
        } else if let accepted, let snapshot, accepted.target != nil || accepted.advice.source != nil {
            pinned = Origin(scene: snapshot, command: accepted.context)
        }
        if !draft.isEmpty, let exposure, ProcessInfo.processInfo.systemUptime - exposure.start >= 2 {
            recordFeedback(exposure.category.rawValue, key: Self.ignoredKey)
        }
        accepted = nil
        frozen = false
        guard pinned == nil, enabled, model.canSuggestCommands, snapshot != nil, draft.count <= 160 else {
            clearResults()
            return
        }
        let scene = context(model.commandApplication)
        clearResults(keepRows: snapshot == scene && !draft.isEmpty && model.showsCommandList)
        snapshot = scene
        let request = request(for: scene, draft: draft, observation: invocation)
        let token = UUID()
        ticket = token
        let connection = model.settings.mainConnection
        let key = draft.isEmpty ? PredictionKey(scene, request, connection) : nil
        if !retrying, let key, let ready = reusable(key) {
            generation = Task { [weak self] in
                await self?.model.barContext.awaitCapture()
                guard !Task.isCancelled else { return }
                let items = try? await ready.value
                guard let self, !Task.isCancelled, self.ticket == token else { return }
                if let items {
                    #if DEBUG
                    self.reused += 1
                    #endif
                    self.publish(items, scene: scene, draft: draft, token: token)
                    guard self.ticket == token, !self.frozen, self.results.isEmpty else { return }
                }
                self.completed.removeAll { $0.key == key }
                self.predictDraft(retrying: true)
                await self.generation?.value
            }
            return
        }
        #if DEBUG
        if model.isLiveTest && !allowSyntheticCloudCheck {
            if let fixture = predictionFixture, completionFixture == nil {
                publish(fixture(request), scene: scene, draft: draft, token: token)
                return
            }
            if completionFixture == nil { return }
        }
        #endif
        let useCloud = cloudCompletionEnabled && request.permitsCloud && model.settings.modelProvider == .gpt
        generation = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(draft.isEmpty ? 45 : 110))
                await self?.model.barContext.awaitCapture()
                try Task.checkCancellation()
                guard let self else { return }
                let proposals: PredictionResponse
                #if DEBUG
                if let fixture = self.completionFixture {
                    self.publish(await fixture(draft), scene: scene, draft: draft, token: token)
                    return
                }
                #endif
                if useCloud {
                    do { proposals = try await request.cloud(connection) }
                    catch {
                        try Task.checkCancellation()
                        guard !retrying else { throw error }
                        proposals = try await request.local()
                    }
                } else { proposals = try await request.local() }
                self.publish(proposals.items, scene: scene, draft: draft, token: token)
                if let key, self.ticket == token, !self.results.isEmpty {
                    self.remember(Warm(key: key, started: ProcessInfo.processInfo.systemUptime,
                                       task: Task { proposals.items }))
                }
            } catch is CancellationError {} catch {
                if let self, self.ticket == token { self.clearResults() }
                Diagnostics.record("prediction_unavailable", ["category": Diagnostics.category(error)])
            }
        }
    }

    private func publish(_ proposals: [PredictionAdvice], scene: Context, draft: String, token: UUID) {
        guard ticket == token, !frozen, model.canSuggestCommands, model.command == draft,
              model.selectedCommandSuggestion == nil else { return }
        guard scene == context(model.commandApplication) else {
            contextChanged()
            return
        }
        let removed = Set(model.preferences.stringArray(forKey: Self.removedKey) ?? [])
        var seen = Set<String>()
        let context = CommandSnapshot(model, owner: nil, forced: false)
        for item in proposals.prefix(10) {
            var suffix = item.suffix
            guard !suffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, suffix.count <= 100,
                  !suffix.contains(where: { $0.isNewline }), !JevRequestTriage.containsSensitiveText(suffix) else { continue }
            var target: Target?
            switch item.action {
            case .reading:
                guard let source = item.source, item.intent != nil, item.target == nil,
                      context.availableSources.contains(source.rawValue) else { continue }
            case .pause, .resume, .followUp, .continueTask:
                guard let index = scene.objects.indices.first(where: { item.target == "t" + String($0) }) else { continue }
                var object = scene.objects[index]
                if item.action == .continueTask, object.signature != nil { object.control = "continueTask" }
                guard (object.control ?? "followUp") == item.action.rawValue, isCurrent(object) else { continue }
                target = object
                if suffix.contains("{name}") {
                    guard !object.name.isEmpty, CommandPredictions.mayLearn(object.name) else { continue }
                    suffix = suffix.replacingOccurrences(of: "{name}", with: object.name)
                }
            case .command:
                guard item.target == nil, item.intent == nil else { continue }
                if let source = item.source, !context.availableSources.contains(source.rawValue) { continue }
            }
            let text = ((item.alternative == true ? "" : draft) + suffix).trimmingCharacters(in: .whitespacesAndNewlines)
            guard text != draft, !text.isEmpty, !text.contains("{name}"), seen.insert(text).inserted,
                  !removed.contains(CommandPredictions.fingerprint(text)) else { continue }
            let proposalContext: CommandSnapshot
            if item.source == .selection {
                guard let chosen = try? context.selectingHighlight(item.selectionHandle) else { continue }
                proposalContext = chosen
            } else { proposalContext = context }
            results.append(Proposal(text: text, advice: item, target: target, context: proposalContext))
        }
        showResults()
    }

    private func showResults() {
        let rows = model.settings.commandSuggestionRowCount
        let inline = model.command.isEmpty ? results.indices.first : results.firstIndex { $0.advice.alternative != true }
        hasInline = inline != nil
        displayed = results.enumerated().filter { $0.offset != inline }.prefix(rows).map(\.element)
        if let inline { displayed.insert(results[inline], at: 0) }
        if model.updatingSuggestions { model.updatingSuggestions = false }
        model.commandSuggestions = displayed.map(\.text)
        exposure = nil
        if model.command.isEmpty, let category = displayed.first?.advice.category {
            exposure = (category, ProcessInfo.processInfo.systemUptime)
        }
    }

    func didRemove(_ text: String) {
        freezeSuggestions()
        if let category = displayed.first(where: { $0.text == text })?.advice.category {
            recordFeedback(category.rawValue, key: Self.dismissedKey)
        }
        var hidden = Set(model.preferences.stringArray(forKey: Self.removedKey) ?? [])
        hidden.insert(CommandPredictions.fingerprint(text))
        model.preferences.set(Array(hidden), forKey: Self.removedKey)
        results.removeAll { $0.text == text }
        model.selectedCommandSuggestion = nil
        showResults()
    }

    func accept(at index: Int) -> String? {
        guard displayed.indices.contains(index), let snapshot, context(snapshot.application) == snapshot,
              displayed[index].target.map(isCurrent) ?? true else {
            model.prepareCommandPredictions(application: model.commandApplication)
            return nil
        }
        freezeSuggestions()
        exposure = nil
        accepted = displayed[index]
        return accepted?.text
    }

    private func reachablePlayer(_ task: SideTask) -> Bool {
        guard task.isMediaTask, !task.hidden, !task.finished, task.terminalLabel == nil,
              task.playing || (task.hasMedia && !model.musicLoading.contains(task.id)) else { return false }
        let controller = model.browserSessions.page(task.id)
        return controller?.disposed == false
    }

    private func isCurrent(_ target: Target) -> Bool {
        guard let task = model.sideTasks.first(where: { $0.id == target.id }), !task.finished, !task.hidden else { return false }
        if target.control == "continueTask" {
            return task.terminalLabel == nil && task.codexWorkspaceID == nil &&
                PreparedRequest.signature(task.id, model: model) == target.signature
        }
        if let replyTo = target.replyTo {
            return task.terminalLabel == nil && task.reading?.messageID == replyTo && task.reading?.phase == .complete
        }
        if task.kind == .timer { return task.title == target.name && (task.deadline == nil) == (target.control == "resume") }
        guard reachablePlayer(task) else { return false }
        return task.title == target.name && (task.playing ? "pause" : "resume") == target.control
    }

    func canSubmit() -> Bool {
        guard accepted != nil || pinned != nil else { return true }
        guard accepted?.target.map(isCurrent) ?? true,
              (pinned?.scene ?? snapshot)?.profile == profile else {
            model.showCommandFailure(model.settings.commandBarLanguage.text("原对象已变化，请重新选择。", "The original target changed. Please select it again."))
            return false
        }
        return true
    }

    func submitted(awaitingContent: Bool = false) {
        if !awaitingContent { pinned = nil }
        else if pinned == nil, let accepted, let snapshot {
            pinned = Origin(scene: snapshot, command: accepted.context)
        }
        defer { accepted = nil; snapshot = nil; clearResults() }
        guard enabled, let item = accepted?.advice else { return }
        recordFeedback(item.category?.rawValue ?? item.intent?.rawValue ?? item.action.rawValue, key: Self.feedbackKey)
    }

    private func recordFeedback(_ category: String, key: String) {
        discardAnticipation()
        var usage = model.preferences.dictionary(forKey: key) as? [String: Int] ?? [:]
        usage[category] = min(100, usage[category, default: 0] + 1)
        model.preferences.set(usage, forKey: key)
    }
}
