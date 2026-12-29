import Combine
import SwiftUI
import WebKit

@MainActor
final class AppModel: ObservableObject {
    lazy var reminderSoundCompletion = ReminderSoundCompletion(model: self)
    @Published var activeReminderSounds: [ReminderSoundChannel: ActiveReminderSound] = [:]
    var reminderRepeatTimer: Timer?
    #if DEBUG
        var playsMutedReminderForCheck = false
        var reminderSoundPlaybackCheck: ((ReminderSound, ReminderIntensity) -> Void)?
        var calendarOpenCheck: ((Bool) -> Void)?
    #endif
    @Published var shellLayout = ShellLayout(
        frame: NSRect(x: 0, y: 0, width: 110, height: 32), compact: NSRect(x: 0, y: 0, width: 110, height: 32),
        content: .zero, edge: nil)
    var compactSourceFrames: [UUID?: CGRect] = [:]
    @Published var edgeParking: EdgeParking
    @Published var edgeRevealed = false { didSet { refreshStackAttention() } }
    @Published var edgeHoveredID: UUID?
    @Published var edgeCardChoices: [String: Bool]
    lazy var attachedCardSizes = AttachedCardSize.load(preferences)
    var resizingCard: (id: UUID, size: NSSize)?
    var measuredProjects: [UUID: CGFloat] = [:]
    var pendingAttachedFit: Task<Void,Never>?
    lazy var edgeHover = EdgeStripHover(model: self)
    var onEdgeMove: ((EdgeMove) -> Void)?
    weak var activityStrip: UserActivityStrip?
    @Published var showsRequestProgress = false { didSet { refreshStackAttention() } }
    @Published var pendingCardTrash: [UUID: CardTrashRequest] = [:] { didSet { refreshStackAttention() } }
    let operationPrompts: OperationPrompts
    var libraryUndoPanel: NSPanel?
    var cardLibraryWindow: NSWindow?
    weak var settingsWindow: NSWindow?
    @Published var libraryDeletion: [UUID] = []
    lazy var libraryMetadata = LibraryRecord.load(preferences)
    lazy var libraryPreviewRoot = (isLiveTest || preferences !== UserDefaults.standard
        ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        : AgentMemoryReset.desktop.root).appendingPathComponent("Card Previews", isDirectory: true)
    @Published var draggingTaskID: UUID? { didSet { refreshStackAttention() } }
    @Published var requestProgress: [UUID: [String]] = [:]
    var applicationCache: (date: Date, apps: [LaunchableApp])?
    #if DEBUG
        var openApplicationCheck: ((URL) async throws -> Void)?
        var codexCommandCheck: ((String) async throws -> CodexCommand.Result)?
    #endif
    @Published var pendingRoutingRequests: [TaskUserRequest] = []
    @Published var routingRequest: TaskUserRequest?
    var taskAliases: [UUID: UUID] = [:]
    var globalRoutingTask: Task<Void, Never>?
    @Published var routingMessage = ""
    @Published var verifiedModelKey: VerifiedModelKey?
    @Published var modelKeyIssue: ModelKeyIssue?
    @Published var showModelKeyPrompt = false
    @Published var mainServiceState = "unknown"
    @Published var fastServiceState = "unknown"
    var fastTriageRetryAfter = Date.distantPast
    var connectionCheckTask: Task<Void, Never>?
    @Published var setupChecking = false
    @Published var configuringPermissions = false
    @Published var selectionReadiness = AccessReadiness.unchecked
    @Published var calendarReadiness = AccessReadiness.unchecked
    @Published var storageReadiness = AccessReadiness.unchecked
    @Published var connectionReadiness = AccessReadiness.unchecked
    var readinessTask: Task<Void, Never>?
    var readinessRecheckPending = false
    var onSetup: (() -> Void)?
    var showPermissionsOnOpen = false
    @Published var notificationAccess: AccessReadiness = .unchecked
    @Published var settingsTabRequested: Int?
    #if DEBUG
        var testPointerDisplay: PresentationDisplay?
        var testMicrophoneReadiness: AccessReadiness = .permissionNeeded
        var pressedMouseButtonsOverride: Int?
        var modelKeyProbe: ((ModelConnection, String) async throws -> [String: Any])?
        var testCredentials: LocalCredentials?
        var readinessConnectionsOverride: (() async -> Void)?
        var readinessStorageOverride: (() throws -> Void)?
    #endif
    @Published var unreadReplyIDs: Set<UUID> = []
    @Published var answerPreview = AnswerPreview()
    var onAnswerPreviewChanged: (() -> Void)?
    var commandSubmissionDisplay: (() -> PresentationDisplay?)?
    var latestUnreadReply: ChatMessage? {
        guard !unreadReplyIDs.isEmpty else { return nil }
        return messages.last {
            unreadReplyIDs.contains($0.id) && $0.taskID != nil && !$0.isUser && $0.issueResolved != true
                && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
    var hasUnreadReply: Bool { latestUnreadReply != nil }
    var focusedFeedbackID: UUID?
    @Published var feedback: RequestFeedback?
    var feedbackTask: Task<Void, Never>?
    var feedbackWakesStack = false
    var backgroundRequest = false
    @Published var taskShelfVisible = false {
        didSet {
            if taskShelfVisible && commandPanelVisible { hideCommandPanel(restoreFocus: false) }
            onResize?(windowSize)
            if taskShelfVisible { onShow?() }
            refreshStackAttention()
        }
    }
    var motionReduced: Bool { settings.reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var shellExpanded: Bool { taskShelfVisible || !collapsed }
    var shellContentSize: NSSize? {
        if taskShelfVisible {
            let chrome: CGFloat = 52 + (compactRailTucked ? 32 : 0) + (lastActionError == nil ? 0 : 34)
            let rows = quickTasks.count
            // Five full rows and a glimpse of the next one when the list scrolls.
            return NSSize(width: 248, height: chrome + (rows == 0 ? 32 : min(256, CGFloat(rows) * 46 + 2)))
        }
        if collapsed { return feedback == nil ? nil : feedbackSize }
        let detail = windowSize
        return NSSize(width: detail.width, height: detail.height + (feedback == nil ? 0 : feedbackSize.height))
    }
    weak var requestObserver: (any RequestObserver)?
    #if FERRILA_TRACELAB
    lazy var traceLab = TraceLabLog(model: self)
    #endif
    lazy var barContext = BarContext(model: self)
    lazy var predictionEngine = PredictionEngine(model: self)
    lazy var presentationMemory = PresentationMemory(model: self)
    #if canImport(Sparkle)
    let updates = WebKitUpdates()
    #endif
    lazy var floatingWindows = FloatingTaskWindows(model: self)
    lazy var readingRequests = ReadingRequests(model: self)
    @Published var detachedIDs: Set<UUID> = []
    @Published var timerWindowOwners: [UUID: UUID] = [:]
    var timerDrafts: [UUID: TimerCard.Draft] = [:]
    var capsuleFrame: NSRect {
        docked && shellLayout.edge == nil ? shellLayout.frame : shellLayout.presentedCompact
    }
    var reservedWindowFrames: () -> [NSRect] = { [] }
    var cardReminderValues: [UUID: CardReminderObservation] = [:]
    @Published var clipboardSession: ClipboardSession?
    @Published var projectActivities: [UUID:ProjectActivity] = [:]
    @Published var sideTasks: [SideTask] = [] {
        didSet {
            if let session = clipboardSession, !sideTasks.contains(where: {
                $0.id == session.owner && !$0.hidden && $0.terminalLabel == nil && $0.clipboardOrder != nil
            }) { clipboardSession = nil }
            if !projectActivities.isEmpty { floatingWindows.reconcileActivities(sideTasks) }
            observeCardReminders()
            let signature: (SideTask) -> String = {
                "\($0.id):\($0.kind):\($0.hidden):\($0.playing):\($0.finished):\($0.isMediaTask):\($0.deadline != nil)"
            }
            if oldValue.map(signature) != sideTasks.map(signature) {
                taskRanking.schedule()
                if sessionStarted { predictionEngine.contextChanged() }
                if !detachedIDs.isEmpty || !timerDrafts.isEmpty || oldValue.contains(where: { $0.reading != nil }) {
                    let missing = Set(oldValue.map(\.id)).subtracting(sideTasks.map(\.id))
                    for id in missing { removePresentation(id) }
                }
            }
        }
    }
    @Published var learnedTaskOrder: [UUID] = []
    var sessionStarted = false
    lazy var interfaceMemory = InterfaceMemory(defaults: preferences)
    lazy var taskRanking = TaskRanking(model: self)
    @Published var taskOrder: [UUID] = []
    @Published var selectedTaskID: UUID? {
        didSet { if selectedTaskID != oldValue { pendingAttachedFit?.cancel() } }
    }
    @Published var interfaceJobs: [UUID: Task<Void, Never>] = [:]
    @Published var taskActivityReceipts: [UUID: TaskActivityReceipt] = [:] { didSet { refreshStackAttention() } }
    @Published var capsuleAttention: [UUID: CapsuleAttention] = [:]
    @Published var reminders: [PresentedCardReminder] = []
    var latestPresentedReminderID: UUID?
    var onRemindersChanged: (() -> Void)?
    var taskRevisions = TaskRevisionLedger()
    @Published var commandPanelVisible = false { didSet { refreshStackAttention() } }
    @Published var browserRevision = 0
    @Published var musicPlayback: [UUID: MusicPlayback] = [:]
    @Published var musicLoading: Set<UUID> = []
    @Published var musicQueueExpanded: Set<UUID> = []
    @Published var musicErrors: [UUID: String] = [:]
    var musicJobs: [UUID: Task<Void, Never>] = [:]
    var musicRevisions: [UUID: UUID] = [:]
    var dataRefreshTimer: Timer?
    var dataRefreshAttempts: [UUID: Date] = [:]
    var taskClock: Timer?
    var lastTaskClockTick: Date?
    var requestReceivedAt: Date {
        get { currentRun.receivedAt }
        set { currentRun.receivedAt = newValue }
    }
    @Published var shortcutStatus = "Ready"
    var onShortcutChanged: (() -> Void)?
    var onCommandResize: ((Double) -> Void)?
    var onCommandPanel: ((Bool, Bool) -> Void)?
    @Published var surface = SurfacePlan.empty
    @Published var collapsed = true {
        didSet {
            if collapsed { pendingAttachedFit?.cancel() }
            refreshStackAttention()
        }
    }
    var clickExpanded = false
    @Published var menuTracking = false { didSet { refreshStackAttention() } }
    @Published var chatVisible = false
    @Published var commandFocusRequest = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var webExpanded = false
    @Published private(set) var preferredWebSize = NSSize(width: 320, height: 220)
    var shelfArchive = SavedTaskList()
    var historyArchive = SavedTaskList()
    lazy var playbackSources = PlaybackSourceMemory(preferences)
    let preferences: UserDefaults
    private let memoryURL: URL?
    lazy var memoryDB = MemoryDatabase(url: memoryURL)
    lazy var siteMemory = SiteMemory(model: self)
    lazy var work = WorkRepository(defaults: isLiveTest && preferences === UserDefaults.standard
        ? UserDefaults(suiteName:"orvlet.work.check." + UUID().uuidString)! : preferences, recoverInterrupted: true)
    var extensionStorage: AnyObject?
    lazy var systemBrowserHost = SystemBrowserHost(root: isLiveTest || preferences !== UserDefaults.standard
        ? FileManager.default.temporaryDirectory.appendingPathComponent("orvlet-browser-test-" + UUID().uuidString) : nil)
    lazy var nativeBrowserHost = SystemBrowserHost(root: nativeBrowserTestRoot, native: true)
    lazy var nativeExtensions = NativeExtensions(root: nativeBrowserHost.root)
    private var nativeBrowserTestRoot: URL? {
        guard isLiveTest || preferences !== UserDefaults.standard else { return nil }
        if let path = ProcessInfo.processInfo.environment["ORVLET_NATIVE_CHECK_PROFILE"] { return URL(fileURLWithPath: path) }
        return FileManager.default.temporaryDirectory.appendingPathComponent("orvlet-native-test-" + UUID().uuidString)
    }
    var usesNativeBrowser: Bool { NativeChromium.enabled && settings.browserEngine == .builtIn }
    var configuredBrowserHost: SystemBrowserHost? {
        if usesNativeBrowser { return nativeBrowserHost }
        return settings.browserEngine == .systemBrowser ? systemBrowserHost : nil
    }
    @Published var workJobTokens: [UUID: WorkJobToken] = [:] {
        willSet {
            for (id, token) in workJobTokens where newValue[id] != token { token.send(.cancelled) }
        }
    }
    @Published var workJobs: [UUID: Task<Void, Never>] = [:]
    var journalQueue: [UUID: (generation: UUID, tail: UUID, job: Task<Void, Never>)] = [:]
    lazy var sessions = SessionStore(defaults: preferences)
    @Published var recentSessions: [SavedSession] = []
    @Published var restoringSession = false
    var restoreTask: Task<Void, Never>?
    var dormantLaunchSession: SavedSession?
    var restoreRevision = 0
    var lastSessionSave = Date.distantPast
    var queuedRestoreAction: (() -> Void)?
    init(defaults: UserDefaults = .standard, memoryURL: URL? = nil, operationPrompts: OperationPrompts? = nil) {
        WebRenderer.shared.start()
        self.operationPrompts = operationPrompts ?? OperationPrompts()
        #if DEBUG
        let defaults = defaults === UserDefaults.standard && DebugHarness.selected() == .composerInputCheck
            ? UserDefaults(suiteName:FreshExperiment.newSuite())! : defaults
        #endif
        preferences = defaults
        settings = AppSettings.load(from: defaults)
        edgeParking = EdgeParking.restore(defaults)
        edgeCardChoices = defaults.dictionary(forKey: "capsule.edgeCards") as? [String: Bool] ?? [:]
        let desktopProfile = defaults === UserDefaults.standard && !MemoryDatabase.runsChecks
        attachmentStore = AttachmentStore(defaults: defaults, desktop: desktopProfile)
        self.memoryURL = memoryURL ?? (desktopProfile ? MemoryDatabase.localURL : nil)
        do { attachmentDrafts = try attachmentStore.load() }
        catch { lastActionError = error.localizedDescription }
        if NativeChromium.enabled, !CommandLine.arguments.contains("--background-checks"),
            !CommandLine.arguments.contains("--native-browser-check"), defaults === UserDefaults.standard,
            !defaults.bool(forKey: "nativeChromiumDefaultApplied") {
            settings.browserEngine = .builtIn
            settings.save()
            defaults.set(true, forKey: "nativeChromiumDefaultApplied")
        }
        if defaults !== UserDefaults.standard { settings.browserEngine = .builtIn }
        if let data = defaults.data(forKey: "conversation.v1"),
            let saved = try? JSONDecoder().decode([ChatMessage].self, from: data)
        {
            messages = saved.filter { $0.taskID != nil }
        }
        if let data = defaults.data(forKey: "taskHistory.v1") { archivedTaskHistory = historyArchive.read(data) }
        resumePendingConversationClear()
        if let saved = defaults.dictionary(forKey: "webWindowSize"),
            let w = saved["width"] as? Double, let h = saved["height"] as? Double, w.isFinite, h.isFinite
        {
            preferredWebSize = Self.boundedWebSize(NSSize(width: w, height: h))
        }
    }
    static let minimumWebSize = NSSize(width: 280, height: 200)
    static func boundedWebSize(_ size: NSSize) -> NSSize {
        NSSize(
            width: min(10000, max(minimumWebSize.width, size.width)),
            height: min(10000, max(minimumWebSize.height, size.height)))
    }
    var showingWeb: Bool { !collapsed && webExpanded }
    func rememberWebSize(_ size: NSSize) {
        guard showingWeb, !taskShelfVisible, size.width.isFinite, size.height.isFinite else { return }
        preferredWebSize = Self.boundedWebSize(size)
        if !isLiveTest {
            preferences.set(
                ["width": preferredWebSize.width, "height": preferredWebSize.height], forKey: "webWindowSize")
        }
    }
    @Published var isPlaying = false
    @Published var hasMedia = false
    @Published var mediaType = ""
    @Published var volume: Double = 1
    @Published var progress: Double = 0
    @Published var duration: Double = 0
    @Published var webTitle = ""
    @Published var webURL = ""
    @Published var webLoading = false
    @Published var webError: String?
    @Published var handoffSource: HandoffSource? { didSet { if oldValue !== handoffSource { oldValue?.close() } } }
    var visibleHandoff: HandoffSource? {
        guard showingWeb, handoffSource?.taskID == selectedTaskID else { return nil }
        return handoffSource
    }
    @Published var attachmentSelection:AttachmentBatch?
    @Published var pendingTransfer:CardHandoff?
    lazy var cardLinks:[CardLink]=CardLink.read(preferences) {
        didSet { preferences.set(try? JSONEncoder().encode(cardLinks),forKey:CardLink.defaultsKey) }
    }
    var springJob:Task<Void,Never>?
    var springTarget:(id:UUID,prior:UUID?)?
    var attachmentUndo=[AttachmentEdit]()
    var attachmentRedo=[AttachmentEdit]()
    var cutBatch:(batch:AttachmentBatch,name:NSPasteboard.Name,version:Int)?
    let attachmentStore: AttachmentStore
    @Published var exportingContent = false
    var attachmentPicker: NSOpenPanel?
    @Published var attachmentDrafts: AttachmentStore.Index = [:]
    var commandApplication: String?
    @Published var updatingSuggestions = false
    @Published var commandSuggestions: [String] = [] {
        didSet {
            if commandPanelVisible && oldValue != commandSuggestions { onCommandResize?(commandWindowHeight) }
        }
    }
    @Published var selectedCommandSuggestion: Int?
    var composerMarked = false { didSet { if oldValue != composerMarked { refreshCommandSuggestions() } } }
    lazy var voiceInput = CommandDictation(model: self)
    weak var composerField: CommandTextField?
    @Published var composerTextWidth = CommandBarLayout.width
    struct SelectionConsent: Equatable {
        static let height: CGFloat = 96
        let id = UUID()
        let origin: String?
        var recipient: String { origin ?? "—" }
        let count: Int
        let preview: String
    }
    var taskEvents: [TaskEvent] = []
    var requestedLocations: [UUID: TaskLocation] = [:]
    var dialogueJob: Task<Void, Never>?
    var decidingSubmission: BarSubmission?
    @Published var commandActivity: UserActivity?
    var commandDismissal: Task<Void, Never>?
    struct SuspendedBar {
        let selection: NSRange?
    }
    enum ChatDestination: Equatable {
        case shortcut
        case history
        case conversation(UUID, showing: UUID?)
        case reminder(UUID)
    }
    var pendingNavigation: ChatDestination?
    @Published var requestedReplyID: UUID?
    var suspendedBar: SuspendedBar?
    var restoredEditorSelection: NSRange?
    var commandParked = false
    var commandSessionActive: Bool { commandPanelVisible || commandParked }
    var goalConversations=GoalConversationMemory()
    var dialogueTurns: [DialogueTurn] = []
    var displayedQuestionID: UUID?
    var failedTurn: DialogueTurn?
    @Published var dialogueIndex: Int?
    var acceptedDialogueIndex: Int?
    private var commandRevision: UInt64 = 0
    private var pendingRevision: UInt64?
    var pendingCommandUnedited: Bool { pendingRevision == commandRevision && !composerMarked }

    func ownsCommandDelivery(_ id: UUID) -> Bool {
        guard case .delivering(let pending) = dialogue else { return false }
        return pending == id && pendingCommandUnedited
    }

    @Published var dialogue: CommandDialogue? {
        didSet {
            displayedQuestionID = dialogue?.choices.isEmpty == false ? dialogueTurns.last?.messageID : nil
            pendingRevision = commandThinking ? commandRevision : nil
            dialogueIndex = nil
            acceptedDialogueIndex = nil
            if dialogue == nil { failedTurn = nil }
            if conversationTaskID == nil, case .exchange = dialogue, let id = dialogueSource,
               let turn = dialogueTurns.last, turn.clarificationID != nil {
                goalConversations.barQuestions[id] = turn.messageID
            }
            if barMode == .newTask, let id = dialogueSource {
                // The first accepted turn consumes the explicit new-task choice.
                barMode = .reply(id)
                conversationHistoryVisible = true
                do { try transferAttachments(attachments(for:Self.newTaskDraft), from:Self.newTaskDraft, to:id) }
                catch { attachmentIssue = (id,error.localizedDescription) }
            }
            if dialogue?.deciding == true {
                if case .approval(let operation) = oldValue {
                    commandActivity = UserActivity(id: operation.id, title: operation.launchRequest ?? operation.appName,
                        detail: settings.commandBarLanguage.text("正在操作应用", "Performing action"))
                } else if commandActivity == nil {
                    commandActivity = UserActivity(id: UUID(), title: command,
                        detail: settings.commandBarLanguage.text("正在理解请求", "Understanding request"))
                }
            } else { commandActivity = nil }
            updateCommandPresentation()
            if pendingNavigation != nil, dialogue?.deciding != true {
                if case .exchange = dialogue, let message = dialogueTurns.last?.messageID {
                    unreadReplyIDs.insert(message)
                }
                Task { @MainActor [weak self] in self?.resumeChatNavigation() }
            }
            if dialogue != nil { commandSuggestions = []; selectedCommandSuggestion = nil }
            if commandPanelVisible { onCommandResize?(commandWindowHeight) }
        }
    }
    #if DEBUG
    var simulatedPrivacy: [MacPrivacy:AccessReadiness] = [:]
    @Published var simulatedCameraStatus: CameraStatus?
    var commandUnderstandingCheck: (([[String: Any]]) async throws -> String)?
    var projectDecisionCheck: (([String:Any],[String:String]) async throws -> TriageChoice)?
    var commandToolCheck: (([[String: Any]], [[String: Any]]) throws -> [String: Any])?
    #endif
    struct PendingSource {
        let selection: String?
        let selectionID: UUID?
        let trace = RequestTrace.current?.handoff()
        let resume: () -> Void
    }
    var pendingSource: PendingSource? {
        didSet {
            if pendingSource == nil, let trace = oldValue?.trace, RequestTrace.current !== trace { trace.fail() }
        }
    }
    @Published var selectionConsent: SelectionConsent? {
        didSet {
            if selectionConsent == nil {
                pendingSource = nil
                if pendingNavigation != nil { Task { @MainActor [weak self] in self?.resumeChatNavigation() } }
            }
            else { resumeParkedCommand() }
        }
    }
    private(set) var commandEditedAt = Date()
    var retrySources: [UUID: UUID] = [:]
    @Published var retryHints: [UUID: String] = [:]
    @Published var command = "" {
        didSet {
            if command != oldValue {
                if command.isEmpty { showModelKeyPrompt = false }
                commandRevision &+= 1
                acceptedDialogueIndex = nil
                if !command.isEmpty {
                    retryHints[commandAttachmentTarget ?? Self.globalAttachmentDraft] = nil
                    retrySources[commandAttachmentTarget ?? Self.globalAttachmentDraft] = nil
                    commandEditedAt = Date()
                }
                if case .approval = dialogue { cancelDialogue() }
                selectionConsent = nil
                refreshCommandSuggestions()
            }
        }
    }
    @Published var messages: [ChatMessage] = [] {
        didSet {
            if !unreadReplyIDs.isEmpty { unreadReplyIDs.formIntersection(messages.lazy.map(\.id)) }
            pruneAnswerPreview()
            persistConversation()
        }
    }
    @Published var showingTrash = false
    @Published var conversationHistoryVisible = false
    enum BarMode: Equatable {
        case automatic, newTask, reply(UUID)
    }
    @Published var barMode: BarMode = .automatic
    var conversationTaskID: UUID? {
        get { if case .reply(let id) = barMode { return id }; return nil }
        set { barMode = newValue.map(BarMode.reply) ?? .automatic }
    }
    var commandAttachmentTarget: UUID? {
        barMode == .newTask ? Self.newTaskDraft : conversationTaskID
    }
    var commandOwner: UUID? {
        switch dialogue {
        case .delivering(let message): return messages.first { $0.id == message }?.taskID
        case .approval(let operation): return messages.last { $0.requestID == operation.id }?.taskID
        default: return dialogueSource ?? conversationTaskID
        }
    }
    private var dialogueSource: UUID? {
        guard let dialogue else { return nil }
        let anchor: UUID?
        switch dialogue {
        case .exchange: anchor = dialogueTurns.last?.messageID
        case .notice(_, let submitted): anchor = submitted
        default: anchor = nil
        }
        return anchor.flatMap { id in messages.first { $0.id == id }?.taskID }
    }
    var compactConversation: (id: UUID, title: String, bound: Bool)? {
        guard dialogue != nil, !commandThinking, let id = conversationTaskID ?? dialogueSource else { return nil }
        return (id, titleForConversation(id), conversationTaskID != nil)
    }
    @Published var archivedTaskHistory: [SideTask] = []
    var taskMemoryJobs: [UUID: (id: UUID, job: Task<Void, Never>)] = [:]
    var memoryDayObserver: AnyCancellable?
    var dailyMemorySweep: Task<Void, Never>?
    #if DEBUG
        var taskMemoryCompressor: (([ChatMessage], [TaskMemoryFact]) async throws -> [TaskMemoryChange])?
    #endif
    var conversationDrafts: [UUID: String] = [:]
    struct AlternateDraft: Identifiable {
        let id = UUID()
        let text: String
        let origin: UUID
        let files: [LocalAttachment]
    }
    @Published var alternateDrafts: [UUID: [AlternateDraft]] = [:]
    @Published var commandRuns: [RequestRun] = []
    lazy var idleRun = RequestRun(model: self)
    weak var browserRun: RequestRun?
    #if DEBUG
    @Published private var simulatedBusy = false
    var busy: Bool {
        get { simulatedBusy || !commandRuns.isEmpty }
        set { simulatedBusy = newValue; refreshHover(); if !busy { taskRanking.schedule() } }
    }
    #else
    var busy: Bool { !commandRuns.isEmpty }
    #endif
    var activity: String {
        get { currentRun.activity }
        set { currentRun.activity = newValue; recordProgress(newValue) }
    }
    var activeRequest: TaskRequestContext? {
        get { currentRun.context }
        set { objectWillChange.send(); currentRun.context = newValue }
    }
    let taskCode = TaskCodeRuntime()
    lazy var apiData = APIDataService(code: taskCode)
    lazy var taskRuntime = TaskRuntimeEngine(store: self, code: taskCode) { [weak self] id, attempt, error in
        Diagnostics.record(
            "runtime_failure",
            ["taskID": id.uuidString, "attempt": attempt, "type": String(describing: type(of: error))])
        self?.reportTaskIssue(id, source: .runtime, detail: error.localizedDescription)
    }
    @Published var taskActionJobs: [UUID: Task<Void, Never>] = [:]
    @Published var directActions: [UUID: (activity: UserActivity, job: Task<Void, Never>)] = [:]
    @Published var queuedTaskRequests: [TaskUserRequest] = []
    var ambientRequestID: UUID? {
        get { currentRun.ambientID }
        set {
            guard currentRun.ambientID != newValue else { return }
            objectWillChange.send()
            currentRun.ambientID = newValue
            taskRanking.schedule()
        }
    }
    var preferredMediaTaskID: UUID?
    @Published var buildingSurface = false
    @Published var surfaceOrigin = ""
    @Published var pinned = false {
        didSet {
            refreshHover()
            if oldValue != pinned { onResize?(windowSize) }
        }
    }
    var compactRailTucked: Bool {
        pinned && !collapsed && !pendingCardTrash.values.contains { $0.presentation == .floating }
    }
    @Published var activeWindowPlayer: WindowPlayer?
    @Published var addressFocusRequest = 0
    @Published var editingWebAddress = false
    @Published var pointerNearSourceControls = false
    var hasWebAddressBar: Bool {
        showingWeb && visibleHandoff?.document == nil && visibleHandoff?.isBrowserManager != true
    }
    var floatingSourceControls: Bool { hasWebAddressBar && compactRailTucked }
    var detailControlsVisible: Bool {
        guard !sourceIsFullscreen else { return false }
        return !compactRailTucked || menuTracking || editingWebAddress || showsRequestProgress
            || (floatingSourceControls ? pointerNearSourceControls : pointerInside)
            || selectedSideTask.map { cardEditStatus($0.id) != nil } == true
    }
    @Published var history: [HistoryEntry] = []
    @Published var settings: AppSettings {
        didSet {
            if oldValue.mainConnection != settings.mainConnection {
                connectionCheckTask?.cancel()
                verifiedModelKey = nil
                modelKeyIssue = nil
            }
            if oldValue.capsuleMode != settings.capsuleMode {
                edgeHover.reset()
                compactSourceFrames = [:]
                onResize?(windowSize)
                if docked { onShow?() }
            }
            if oldValue.activeProfileID != settings.activeProfileID || oldValue.modelProvider != settings.modelProvider {
                predictionEngine.revokeMaterials()
            }
            if commandPanelVisible && (oldValue.commandBarLanguage != settings.commandBarLanguage ||
                oldValue.activeProfileID != settings.activeProfileID || oldValue.modelProvider != settings.modelProvider) {
                prepareCommandPredictions(application: commandApplication)
            } else if commandPanelVisible && oldValue.commandSuggestionRowCount != settings.commandSuggestionRowCount {
                refreshCommandSuggestions()
            }
            if oldValue.useFast != settings.useFast || oldValue.fast != settings.fast {
                fastTriageRetryAfter = .distantPast
                taskRanking.schedule()
            }
            if oldValue.inactiveStackOpacity != settings.inactiveStackOpacity { onStackOpacity?(stackOpacity) }
            if oldValue.blockAds != settings.blockAds {
                for browser in liveBrowsers where browser.loadedWebView != nil || browser.systemPage != nil {
                    Task { await browser.configureAdBlocking() }
                }
                if let handoffSource { Task { await handoffSource.configureAdBlocking() } }
            }
        }
    }
    @Published var modelAccessIssue: String?
    @Published var adBlockingError: String?
    @Published private(set) var stackDimmed = false { didSet { onStackOpacity?(stackOpacity) } }
    var stackHasKeyboardFocus = false { didSet { refreshStackAttention() } }
    var stackAttentionTask: Task<Void, Never>?
    var onStackOpacity: ((Double) -> Void)?
    var stackOpacity: Double { stackDimmed ? min(1, max(0.1, settings.inactiveStackOpacity)) : 1 }
    var stackNeedsAttention: Bool {
        taskActivityReceipts.values.contains { Date().timeIntervalSince($0.created) < 8 } || feedbackWakesStack
            || pointerInside || edgeRevealed || draggingTaskID != nil || shellExpanded || commandPanelVisible
            || showsRequestProgress || menuTracking || activeInteractions > 0
            || stackHasKeyboardFocus || !capsuleAttention.isEmpty || !pendingCardTrash.isEmpty
    }
    func refreshStackAttention() {
        stackAttentionTask?.cancel()
        stackAttentionTask = nil
        if stackNeedsAttention {
            if stackDimmed { stackDimmed = false }
            return
        }
        guard !stackDimmed else { return }
        stackAttentionTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
                guard let self, !self.stackNeedsAttention else { return }
                self.stackDimmed = true
                self.taskRanking.schedule()
            } catch {}
        }
    }
    @Published var bridgeStatus = ""
    @Published var browserConnected = false
    @Published var externalBrowser = false
    @Published var pointerInside = false
    var previewHovered = false
    @Published var backgroundListening = false
    var hoverTask: Task<Void, Never>?
    var activeInteractions = 0
    @Published var lastActionError: String?
    @Published var attachmentIssue: (target: UUID?, message: String)?
    @Published var inspectedDraftAttachment: LocalAttachment?
    var persistHistory = true
    var isLiveTest = false { didSet { if isLiveTest && !oldValue { messages = [] } } }
    var taskFailed: Bool {
        get { currentRun.failed }
        set { currentRun.failed = newValue }
    }
    var latestIntent: String {
        get { currentRun.intent }
        set { currentRun.intent = newValue }
    }
    var lastInteraction = ""
    var hasCustomSurface = false
    var accent: Color { settings.theme.color }
    var lastObservation: [String: Any] = [:]
    var trackTitle: String { webTitle.isEmpty ? "Ferrila" : webTitle }
    var fullCompactSize: NSSize {
        docked ? edgeStrip.size : floatingCompactSize
    }
    var floatingStrip: FloatingStripLayout {
        FloatingStripLayout(vertical: settings.compactLayout == .vertical, count: ambientTasks.count)
    }
    var floatingCompactSize: NSSize {
        floatingStrip.size
    }
    var compactSize: NSSize {
        if docked { return edgeStrip.visible.size }
        return stackDimmed ? floatingStrip.idle.size : floatingCompactSize
    }
    var windowSize: NSSize {
        if collapsed { return compactSize }
        if showingWeb { return preferredWebSize }
        return attachedCardSize(selectedSideTask)
    }
    func cardWindowSize(_ card: SideTask?, surfaceHeight: CGFloat? = nil) -> NSSize {
        if card?.scratchpad != nil || card?.attachmentCollection == true { return NSSize(width: 350, height: 286) }
        if let reading = card?.reading {
            let short = reading.intent == .translation && reading.prompt.count < 320 && !reading.requiresPage
            return NSSize(width: 426, height: short ? 216 : 366)
        }
        if card?.kind == .timer {
            let history = timerTool.flatMap { timerDrafts[$0.id] }?.historyExpanded ?? false
            return NSSize(width: 328, height: TimerCard.contentHeight(attachedTimerEntries, historyExpanded: history) + 30)
        }
        if let card, usesMusicCard(card) {
            return NSSize(width: 328, height: musicCardHeight(card) + 30)
        }
        let tray = card.map { !$0.usesProjectFiles && ($0.offersAttachmentTray || !attachments(for: $0.id).isEmpty) } ?? false
        let output = card.flatMap { work.artifact(work.view($0.id)?.selected ?? $0.id)?.workflowOutput }
        let inlineImages = output != nil && card?.presentation.hasOutput == true && card?.presentation.showsImages == true
            && card.map { !attachments(for: $0.id).isEmpty } == true
        let preview: CGFloat = output != nil && card?.rendersWorkflowText != true ? WorkflowOutput.panelHeight : 0
        let disclosure: CGFloat = card?.modelWorkflow == nil ? 0 : WorkflowDisclosure.height
        let trayHeight = card?.taskSurface?.fileView?.embeddedHeight ?? 60
        let contentHeight = surfaceHeight ?? card?.presentation.height ?? 140
        var height = contentHeight + 30 + (tray && !inlineImages ? trayHeight : 0)
            + preview + disclosure + (card.flatMap { workflowIssue(for:$0.id) } == nil ? 0 : 56)
        if let screen = NSScreen.main {
            height = min(height, screen.visibleFrame.height - 48)
        }
        return NSSize(width: 328, height: height)
    }
    var commandThinking: Bool {
        switch dialogue {
        case .choosingDelivery, .thinking, .delivering: return true
        default: return false
        }
    }
    var commandWindowHeight: Double {
        let continuing = conversationHistoryVisible && conversationTaskID != nil && (dialogue == nil || commandThinking)
        let extra = CommandBarLayout.draftHeight(command, continuing: continuing, lineWidth: composerTextWidth) - CommandBarLayout.editorHeight
            + commandAttachmentHeight
        let keyHeight = showModelKeyPrompt ? CommandBarLayout.keyPromptHeight : 0
        if commandThinking && continuing { return historyContentHeight + 100 + extra + keyHeight }
        var height = CommandBarLayout.inputHeight + extra
        if let dialogue { return height + keyHeight + dialogue.height + (compactConversation == nil ? 0 : 30) }
        if conversationHistoryVisible {
            height = historyContentHeight + 100 + (continuing ? extra : 0)
        } else if selectionConsent != nil {
            height += SelectionConsent.height
        } else if showsCommandList {
            height += 1 + CommandBarLayout.listInset * 2 + Double(commandSuggestionRows.count) * CommandBarLayout.rowHeight
        }
        if !showModelKeyPrompt && conversationTaskID != nil && mainServiceState == "checking" { height += 32 }
        if lastActionError != nil { height += 42 }
        return height + keyHeight
    }
    var onResize: ((NSSize) -> Void)?
    let presentedCapsules = NSHashTable<ProjectSurface.Marker>.weakObjects()
    let presentedProjects = NSHashTable<ProjectSurface.Marker>.weakObjects()
    let projectMounts = NSHashTable<ProjectSurface.Mount>.weakObjects()
    var onHide: (() -> Void)?
    var onShow: (() -> Void)?
    var onSettings: (() -> Void)?
    var onModelSettings: (() -> Void)?
    var agentTask: Task<Void, Never>? {
        get { currentRun.job }
        set { currentRun.job = newValue }
    }
    var agentStopping: Bool {
        get { currentRun.stopping }
        set { objectWillChange.send(); currentRun.stopping = newValue }
    }
    var messagesAfterStop: [String] = []
    let playbackCoordinator = PlaybackCoordinator()
    lazy var browserSessions = BrowserSessions { [unowned self] id in BrowserController(model: self, id: id) }
    var browser: BrowserController { browserSessions.active }
    var liveBrowsers: [BrowserController] { browserSessions.all }
    var agent: AgentController { currentRun.agent }
    lazy var calendarService = CalendarService()
    lazy var bridge = LocalBridge(model: self)
    lazy var adaptive = InterfaceComposer(model: self)
    func start() {
        sessionStarted = true
        loadSideTasks()
        startDailyTaskMemory()
        if let data = preferences.data(forKey: "history"),
            let saved = try? JSONDecoder().decode([HistoryEntry].self, from: data)
        {
            history = saved
        }
        recentSessions = sessions.entries
        if settings.allowAgents { bridge.start() }
        if settings.restoreLastSession, let previous = recentSessions.first {
            restoreSessionOnLaunch(previous)
        }
    }
    func install(_ plan: SurfacePlan, automatic: Bool = false) {
        if automatic && (pinned || !settings.autoAdapt) { return }
        browser.rememberMediaSurface(plan, url: webURL)
        var next = plan
        if automatic && backgroundListening { next.components.removeAll { $0.kind == .web } }
        guard !next.components.isEmpty || next.markup != nil else { return }
        let previousSize = windowSize
        surface = next.compacted()
        if windowSize != previousSize { onResize?(windowSize) }
        saveSession(force: true)
        if !busy { upsertWebTask(next) }
        let owner = browser
        Task { try? await owner.bindReadings(next.readings ?? []) }
    }
    func beginBackgroundListening() {
        preferredMediaTaskID = browser.id
        backgroundListening = true
        if !pinned {
            var controls = surface
            controls.components.removeAll { $0.kind == .web }
            if controls.components.isEmpty && controls.markup == nil {
                controls = SurfacePlan(
                    components: [
                        SurfaceComponent(kind: .media),
                        SurfaceComponent(
                            kind: .transport,
                            actions: [
                                SurfaceAction(
                                    label: "Play / Pause", icon: "playpause.fill",
                                    binding: PageBinding(action: "media", operation: "toggle"))
                            ]),
                    ], width: 280, height: 120)
            }
            install(controls)
            if !backgroundRequest && !pointerInside && !chatVisible { collapse() }
        }
        refreshHover()
        saveSession(force: true)
    }
    func endBackgroundListening(clearTaskIntent: Bool = false) {
        backgroundListening = false
        if clearTaskIntent, let i = sideTasks.firstIndex(where: { $0.id == browser.id }) {
            sideTasks[i].listening = false
        }
        refreshHover()
    }
    func performBrowserAction(_ input: [String: Any]) async throws -> [String: Any] {
        if input["action"] as? String == "media", let operation = input["operation"] as? String,
            ["next", "previous"].contains(operation),
            let task = sideTasks.first(where: { $0.id == browser.id }), task.isMediaTask,
            MusicTrack.sourceID(task.sourceURL ?? "") != nil
        {
            try await performMusicControl(task.id, operation: operation,
                requestedAt: agent.nativeRequestActive ? agent.requestStartedAt : Date())
            return try await browser.observe()
        }
        return try await browser.action(input)
    }
    func observation(query: String? = nil) async throws -> [String: Any] {
        let result = try await browser.observe(query: query)
        lastObservation = result
        if isLiveTest {
            Diagnostics.record(
                "page_state",
                result.filter {
                    ["playing", "audible", "hasMedia", "readyState", "muted", "currentTime", "duration", "mediaError"]
                        .contains($0.key)
                })
        }
        return result
    }
}
