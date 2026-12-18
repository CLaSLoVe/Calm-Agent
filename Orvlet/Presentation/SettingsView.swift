import SwiftUI
import WebKit

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var draft: AppSettings
    init(model: AppModel, initialTab: Int = 0) {
        self.model = model
        var settings = model.settings
        if settings.main == Endpoint() && settings.profiles.allSatisfy({ $0.endpoint == Endpoint() }) {
            settings.selectModelProvider(.gpt)
        } else {
            settings.ensureProfiles()
            settings.configureModelProvider()
        }
        _draft = State(initialValue: settings)
        _selectedTab = State(initialValue: initialTab)
        _connectionDetails = State(initialValue: false)
    }
    @State private var showDailySetup = false
    @State private var mainKey = ""
    @State private var fastKey = ""
    enum GeneralSection: String {
        case sounds = "Sounds"
        case browser = "Browser & Extensions"
        case advanced = "Advanced"
    }
    @State private var expanded: Set<GeneralSection> = []
    enum Detail: String {
        case permissions = "Features & Permissions"
        case privacy = "Privacy policy"
        case usage = "Token usage"
    }
    @State private var detail: Detail?
    @State private var notice = ""
    @State private var modelNotice = ""
    @State private var promptNotice = ""
    @State private var mainResult = ""
    @State private var fastResult = ""
    @State private var testing = ""
    @State private var selectedTab = 0
    @State private var advancedDecision = false
    @State private var showServices = false
    @State private var savedKeyAccounts: Set<String> = []
    @State private var keyEdits: [String: String] = [:]
    @State private var connectionDetails = false
    @State private var optionHeld = false
    @State private var modifierMonitor: Any?
    @Environment(\.colorScheme) private var systemScheme
    private var scheme: ColorScheme { draft.appearance.scheme ?? systemScheme }
    var body: some View {
        if showDailySetup {
            DailyPermissionSetup(model: model) { showDailySetup = false }
        } else {
            settingsBody
        }
    }
    private var settingsBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let detail {
                    Button { self.detail = nil } label: {
                        Image(systemName: "chevron.left").frame(width: 24, height: 28)
                    }.buttonStyle(.plain).accessibilityLabel("Back").accessibilityIdentifier("settings-back")
                    Text(detail.rawValue)
                } else {
                    Text("Ferrila")
                }
                Spacer()
            }.font(.system(size: 19, weight: .medium, design: .rounded))
                .frame(height: 32).padding(.horizontal, 28).padding(.vertical, 15)
            SettingsTabBar(selection: Binding(get: { selectedTab }, set: { detail = nil; selectedTab = $0 }), accent: draft.theme.color, reducedMotion: model.motionReduced)
                .padding(.horizontal, 25).padding(.bottom, 16)
            ZStack(alignment: .top) {
                settingsPage.id(detail?.rawValue ?? String(selectedTab)).transition(.opacity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipped()
            .animation(CalmMotion.animation(reduced: model.motionReduced), value: selectedTab)
            .animation(CalmMotion.animation(reduced: model.motionReduced), value: detail)

        }.frame(width: 520, height: 710).tint(draft.theme.color)
            .background(CalmVisualStyle.windowFill(scheme))
            .environment(\.calmReducedMotion, model.motionReduced)
            .environment(\.colorScheme, scheme)
            .preferredColorScheme(draft.appearance.scheme)
            .onChange(of: draft.capsuleMode) { _, _ in persistPreferences() }
            .onChange(of: draft.compactLayout) { _, _ in persistPreferences() }
            .onChange(of: draft.compactTaskLimit) { _, _ in persistPreferences() }
            .onChange(of: model.settings.appearance) { _, value in draft.appearance = value }
            .onChange(of: model.settings.theme) { _, value in draft.theme = value }
            .onChange(of: model.settings.capsuleMode) { _, value in draft.capsuleMode = value }
            .onChange(of: model.settings.compactLayout) { _, value in draft.compactLayout = value }
            .onChange(of: model.settings.compactTaskLimit) { _, value in draft.compactTaskLimit = value }
            .onAppear {
                if model.showPermissionsOnOpen { detail = .permissions; model.showPermissionsOnOpen = false }
                model.settingsTabRequested = nil
                optionHeld = NSEvent.modifierFlags.contains(.option)
                if modifierMonitor == nil {
                    modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                        optionHeld = event.modifierFlags.contains(.option)
                        return event
                    }
                }
            }
            .onChange(of: selectedTab) { old, _ in
                if old == 0 {
                    model.stopReminderPreview()
                    notice = ""
                }
            }
            .onDisappear {
                if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
                modifierMonitor = nil
                model.stopReminderPreview()
                optionHeld = false
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                optionHeld = false
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                optionHeld = NSEvent.modifierFlags.contains(.option)
            }
            .task(id: [draft.mainConnection.keyAccount, draft.fastKeyAccount]) {
                guard !model.isLiveTest else { return }
                for account in [draft.mainConnection.keyAccount, draft.fastKeyAccount] {
                    let value = try? await SecretStore.loadAvailable(account)
                    guard !Task.isCancelled else { return }
                    if let value, !value.isEmpty {
                        savedKeyAccounts.insert(account)
                    } else {
                        savedKeyAccounts.remove(account)
                    }
                }
            }
            .onChange(of: model.settingsTabRequested) { _, value in
                if let value {
                    detail = model.showPermissionsOnOpen ? .permissions : nil
                    model.showPermissionsOnOpen = false
                    selectedTab = value
                    model.settingsTabRequested = nil
                }
            }
            .onChange(of: draft.main) { _, _ in
                if draft.main != draft.main.toolCompatible { draft.main = draft.main.toolCompatible }
                modelNotice = ""
                mainResult = ""
            }
            .onChange(of: draft.fast) { _, _ in modelNotice = "" }
            .onChange(of: draft.useFast) { _, _ in modelNotice = "" }
            .onChange(of: mainKey) { _, _ in modelNotice = "" }
            .onChange(of: fastKey) { _, _ in modelNotice = "" }
            .onChange(of: draft.theme) { _, _ in persistPreferences() }
            .onChange(of: draft.appearance) { _, _ in persistPreferences() }
            .onChange(of: draft.expandOnHover) { _, _ in persistPreferences() }
            .onChange(of: draft.inactiveStackOpacity) { _, _ in persistPreferences() }
            .onChange(of: draft.browserEngine) { _, _ in persistPreferences() }
            .onChange(of: draft.commandSuggestionRowCount) { _, _ in persistPreferences() }
            .onChange(of: draft.shortcut) { _, _ in persistPreferences() }
            .onChange(of: draft.restoreLastSession) { _, _ in persistPreferences() }
            .onChange(of: draft.resumePlaybackOnLaunch) { _, _ in persistPreferences() }

    }
    private var settingsPage: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 15) {
                    switch detail {
                    case .permissions: permissions
                    case .usage: TokenUsageView()
                    case .privacy: PrivacyNotice(chinese: false)
                    case nil:
                        switch selectedTab {
                        case 0: general
                        case 1: intelligence
                        default: dataSettings
                        }
                    }
                }
                .padding(.horizontal, 25).padding(.bottom, 18)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }.scrollIndicators(.automatic)
            if selectedTab == 1 && detail == nil {
                Divider().opacity(0.4)
                HStack(spacing: 12) {
                    Label(
                        modelNotice.isEmpty ? "Save to apply model changes" : modelNotice,
                        systemImage: modelNotice == "Saved" ? "checkmark.circle" : "lock"
                    )
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    Button("Save changes") { save() }
                        .accessibilityIdentifier("save-model-settings")
                        .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction).disabled(
                            !testing.isEmpty)
                }.padding(.horizontal, 25).padding(.vertical, 18)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
    func persistPreferences() {
        let shortcutChanged = model.settings.shortcut != draft.shortcut
        model.setCompactLayout(draft.compactLayout)
        model.setCompactTaskLimit(draft.compactTaskLimit)
        model.settings.applyPreferences(from: draft)
        if !model.isLiveTest { model.settings.save() }
        if shortcutChanged { model.onShortcutChanged?() }
        model.refreshHover()
    }
    private func destination(_ page: Detail, _ icon: String) -> some View {
        Button { detail = page } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary)
                Text(page.rawValue)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            }.frame(height: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("settings-\(page)")
    }

    private func disclosure<Content: View>(
        _ section: GeneralSection, _ icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let open = expanded.contains(section)
        let motion = CalmMotion.layout(reduced: model.motionReduced)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if open && section == .sounds { model.stopReminderPreview() }
                if section == .advanced { notice = "" }
                withAnimation(motion) {
                    if open { expanded.remove(section) } else { expanded.insert(section) }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary)
                    Text(section.rawValue)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }.frame(height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings-\(section)")
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            VStack(alignment: .leading, spacing: 0) {
                if open {
                    VStack(alignment: .leading, spacing: 13, content: content)
                        .padding(.leading, 30).padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(RevealExpandedControls())
                        .transition(.opacity)
                }
            }.clipped()
        }
    }

    private var general: some View {
        VStack(spacing: 12) {
            card {
                HStack {
                    Text("Keyboard shortcut")
                    Spacer()
                    Picker("Keyboard shortcut", selection: $draft.shortcut) {
                        ForEach(SummonShortcut.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().frame(width: 150)
                }
                if model.shortcutStatus != "Ready" {
                    Text(model.shortcutStatus).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            compactAppearance
            #if canImport(Sparkle)
            card { WebKitUpdateRow(model:model,updates:model.updates) }
            #endif
            card {
                VStack(spacing: 4) {
                    disclosure(.sounds, "speaker.wave.2") {
                        reminderSoundRow("Alarm sound", .persistent, $draft.alarmSound)
                        reminderSoundRow("Message sound", .brief, $draft.messageSound)
                    }
                    disclosure(.browser, "globe") {
                        SystemBrowserSettings(model: model, engine: $draft.browserEngine)
                        if draft.browserEngine == .builtIn, !NativeChromium.available, #available(macOS 15.4, *) {
                            BrowserExtensionSettings(host: model.extensions, web: model.handoffSource?.webView ?? model.browser.webView)
                        }
                        if let error = model.adBlockingError { Text(error).foregroundStyle(.secondary) }
                    }
                    disclosure(.advanced, "slider.horizontal.3") { advanced }
                }
            }
        }.controlSize(.small)
    }

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Suggestion rows")
                Spacer()
                Picker("Suggestion rows", selection: $draft.commandSuggestionRowCount) {
                    ForEach(AppSettings.commandSuggestionRowCounts, id: \.self) { count in
                        Text(count == 0 ? "Inline only" : String(count)).tag(count)
                    }
                }.labelsHidden().frame(width: 150).accessibilityIdentifier("command-suggestion-rows")
            }
            Divider()
            Button("Search & MCP…") { showServices.toggle() }
                .accessibilityIdentifier("settings-services")
                .popover(isPresented:$showServices) { ScrollView { ServiceSettings(model:model) }.frame(width:398,height:258) }
            preferenceToggle("Restore last session", value: $draft.restoreLastSession)
            if draft.restoreLastSession {
                preferenceToggle("Resume playback", value: $draft.resumePlaybackOnLaunch)
            }
            Divider()
            HStack {
                Button("Copy diagnostics") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Diagnostics.supportSummary(), forType: .string)
                    notice = "Copied"
                }
                .accessibilityIdentifier("settings-copy-diagnostics")
                Text(notice).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }.controlSize(.small)
    }

    private func reminderSoundRow(_ label: String, _ persistence: ReminderPersistence, _ selection: Binding<ReminderSound>) -> some View {
        let previewing = model.activeReminderSounds[.preview]?.persistence == persistence
        let previewLabel = (previewing ? "Stop preview of " : "Preview ") + label.lowercased()
        return HStack(spacing: 8) {
            Text(label)
            Spacer()
            ReminderTonePicker(label: label, persistence: persistence, selection: Binding(get: {
                selection.wrappedValue
            }, set: { tone in
                selection.wrappedValue = tone
                persistPreferences()
                model.changeReminderTone(for: persistence)
            }))
            .frame(width: 138, height: 20)
            Button {
                if previewing { model.stopReminderPreview() }
                else { model.playReminderSound(persistence: persistence) }
            } label: {
                Image(systemName: previewing ? "stop.fill" : "play.fill").frame(width: 16)
            }
            .disabled(selection.wrappedValue == .silent)
            .accessibilityLabel(previewLabel)
            .accessibilityIdentifier("preview-\(persistence.rawValue)")
            .help(previewLabel)
        }
    }

    var compactAppearance: some View {
        card {
            HStack {
                Text("Appearance")
                Spacer()
                Picker("Appearance", selection: $draft.appearance) {
                    ForEach(AppAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 226)
            }
            HStack {
                Text("Accent color")
                Spacer()
                HStack(spacing: 14) {
                    ForEach(ThemeTone.allCases, id: \.self) { tone in
                        Button { draft.theme = tone } label: {
                            Circle().fill(tone.color).frame(width: 22, height: 22)
                                .overlay {
                                    if draft.theme == tone {
                                        Circle().strokeBorder(.primary.opacity(0.65), lineWidth: 1.5).padding(-4)
                                    }
                                }
                        }.buttonStyle(.plain).accessibilityLabel(tone.title).help(tone.title)
                            .accessibilityAddTraits(draft.theme == tone ? [.isSelected] : [])
                    }
                }.frame(width: 226)
            }
            Divider()
            HStack {
                Text("Capsule mode")
                Spacer()
                Picker("Capsule mode", selection: $draft.capsuleMode) {
                    ForEach(CapsuleMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 226)
                    .accessibilityIdentifier("capsule-mode")
            }
            HStack {
                if draft.capsuleMode == .floating {
                    Text("Layout")
                    Spacer()
                    Picker("Layout", selection: $draft.compactLayout) {
                        ForEach(CompactLayout.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 226)
                } else {
                    Text("Edge")
                    Spacer()
                    Picker("Edge", selection: Binding(get: { model.edgeParking.edge }, set: model.setCapsuleEdge)) {
                        ForEach(CapsuleEdge.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 226)
                        .accessibilityIdentifier("capsule-edge")
                }
            }
            HStack {
                Text("Visible tasks").frame(width: 116, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { Double(draft.compactTaskLimit) },
                        set: { draft.compactTaskLimit = Int($0.rounded()) }),
                    in: Double(
                        AppSettings.compactTaskLimits.lowerBound)...Double(AppSettings.compactTaskLimits.upperBound),
                    step: 1
                ).accessibilityLabel("Visible tasks")
                    .accessibilityValue("\(draft.compactTaskLimit)")
                Text("\(draft.compactTaskLimit)").font(.system(size: 11)).monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
            HStack {
                Text("Idle opacity").frame(width: 116, alignment: .leading)
                Slider(value: $draft.inactiveStackOpacity, in: 0.1...1, step: 0.05).accessibilityLabel(
                    "Inactive stack opacity")
                Text("\(Int((draft.inactiveStackOpacity * 100).rounded()))%").font(.system(size: 11)).monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
            if !model.taskOrder.isEmpty {
                Button("Use automatic order") { model.resetTaskOrder() }.font(.system(size: 11))
            }
            if draft.capsuleMode == .floating {
                preferenceToggle("Expand on hover", value: $draft.expandOnHover)
            }
        }
    }
    var intelligence: some View {
        VStack(spacing: 18) {
            if optionHeld {
                Picker("Provider", selection: Binding(get: { draft.modelProvider }, set: switchProvider)) {
                    ForEach(ModelProvider.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("settings-provider")
            }
            if draft.activeProfileID == model.settings.activeProfileID,
               draft.main == model.settings.main,
               model.mainServiceState == "unavailable" || model.fastServiceState == "unavailable" {
                Text(model.mainServiceState == "unavailable" ? "Model connection failed. Check your key and connection." :
                    "\(draft.decisionAPI.title) is unavailable. Test the connection again.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if draft.modelProvider == .gpt {
                card {
                    GPTModePicker(mode: $draft.main.gptMode, accent: draft.theme.color, reducedMotion: model.motionReduced)
                    HStack {
                        Text("Default card model").font(.system(size: 13, weight: .medium))
                        Spacer()
                        CardModelPicker(model: draft.defaultCardModel, label: "Default card model") { choice in
                            if let choice { draft.defaultCardModel = choice }
                        }.frame(width: 106)
                    }
                }
                card {
                    keyEntry("OpenAI API Key", value: $mainKey, account: draft.mainConnection.keyAccount)
                    connectionTest("main")
                    if providerProfiles.count > 1 {
                        DisclosureGroup("Saved connections") { profilePicker }
                            .font(.system(size: 12))
                    }
                }
            } else {
                card {
                    HStack {
                        Text("Main model").font(.system(size: 13, weight: .medium))
                        Spacer()
                        if providerProfiles.count > 1 { profilePicker }
                        Button {
                            rememberKeyEdit()
                            draft.addProfile()
                            draft.configureModelProvider()
                            mainKey = ""; mainResult = ""
                        } label: { Image(systemName: "plus") }
                            .buttonStyle(.borderless).help("Add connection").accessibilityLabel("Add connection")
                    }
                    entry("Base URL", placeholder: "https://example.com/v1", text: Binding(
                        get: { draft.main.baseURL }, set: { value in
                            rememberKeyEdit()
                            let oldHost = draft.main.completionURL?.host
                            draft.main.baseURL = value
                            if oldHost != draft.main.completionURL?.host { mainKey = ""; mainResult = "" }
                            draft.storeActiveProfile()
                        }))
                    entry("Model", placeholder: "Model ID", text: $draft.main.model)
                        .accessibilityIdentifier("custom-model-id")
                    if draft.main.options.authentication != .none {
                        keyEntry("API Key", value: $mainKey, account: draft.mainConnection.keyAccount)
                    }
                    connectionTest("main")
                    DisclosureGroup("Advanced", isExpanded: $connectionDetails) {
                        entry("Connection name", placeholder: "My model", text: Binding(
                            get: { draft.profiles.first(where: { $0.id == draft.activeProfileID })?.name ?? "" },
                            set: { name in
                                if let i = draft.profiles.firstIndex(where: { $0.id == draft.activeProfileID }) {
                                    draft.profiles[i].name = name
                                }
                            }))
                        ModelAdvancedSettings(endpoint: $draft.main)
                        Toggle("Supports images", isOn: $draft.main.vision).toggleStyle(.switch).controlSize(.small)
                        if providerProfiles.count > 1 {
                            Button("Remove connection", role: .destructive) { removeConnection() }.font(.system(size: 11))
                        }
                    }.font(.system(size: 12))
                }
                card {
                    Text("Jev").font(.system(size: 13, weight: .medium))
                    keyEntry("Jev API Key", value: $fastKey, account: draft.fastKeyAccount)
                    connectionTest("fast")
                    DisclosureGroup("Advanced", isExpanded: $advancedDecision) {
                        entry("Base URL", placeholder: DecisionAPI.jev.defaultEndpoint.baseURL, text: Binding(
                            get: { draft.fast.baseURL }, set: { value in
                                rememberKeyEdit()
                                let oldHost = draft.fast.completionURL?.host
                                draft.fast.baseURL = value
                                if oldHost != draft.fast.completionURL?.host {
                                    draft.fastCredentialID = UUID().uuidString
                                    draft.fastKeyReference = nil
                                    fastKey = ""; fastResult = ""
                                }
                            }))
                        entry("Model", placeholder: "jev-latest", text: $draft.fast.model)
                    }.font(.system(size: 12))
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                Button { detail = .usage } label: {
                    TokenUsageRow()
                }.buttonStyle(.plain).accessibilityIdentifier("settings-usage")
                Divider().opacity(0.55)
                Button {
                    let store = PromptStore.current
                    do {
                        try store.prepare()
                        promptNotice = store.warning
                        if !MemoryDatabase.runsChecks && !NSWorkspace.shared.open(store.directory) {
                            promptNotice = "Couldn’t open " + store.directory.path
                        }
                    } catch {
                        promptNotice = "Couldn’t prepare the prompts folder. Check its permissions and contents."
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                        Text("Prompt folder")
                        Spacer()
                        Image(systemName: "arrow.up.forward").font(.system(size: 10, weight: .medium))
                    }.contentShape(Rectangle())
                }
                .font(.system(size: 13, weight: .medium)).buttonStyle(.plain)
                .accessibilityIdentifier("settings-custom-prompts")
                .help("Open the prompts folder and create missing templates")
                if !promptNotice.isEmpty {
                    Text(promptNotice).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings-prompt-warning")
                }
            }
            .padding(.horizontal, 5)
            .onAppear { promptNotice = PromptStore.current.warning }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                promptNotice = PromptStore.current.warning
            }
            if optionHeld && !SystemBrowserApplication.sandboxed {
                Button("Restore previous profiles…") { restorePreviousProfiles() }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }.disabled(!testing.isEmpty)
    }
    private var providerProfiles: [ModelProfile] {
        draft.profiles.filter { ModelProvider.provider(for: $0.endpoint) == draft.modelProvider }
    }
    private var profilePicker: some View {
        Picker("Connection", selection: Binding(get: { draft.activeProfileID }, set: switchProfile)) {
            ForEach(providerProfiles) { Text($0.name).tag($0.id) }
        }.labelsHidden().frame(maxWidth: 180).accessibilityLabel("Saved connection")
    }
    private func connectionTest(_ which: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            testButton(which, title: "Test connection")
            let result = which == "main" ? mainResult : fastResult
            if !result.isEmpty {
                Text(result).font(.system(size: 11)).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    func switchProvider(_ provider: ModelProvider) {
        rememberKeyEdit()
        draft.selectModelProvider(provider)
        mainKey = keyEdits[draft.mainConnection.keyAccount] ?? ""
        fastKey = keyEdits[draft.fastKeyAccount] ?? ""
        mainResult = ""; fastResult = ""; modelNotice = ""
        connectionDetails = false; advancedDecision = false
    }
    func removeConnection() {
        rememberKeyEdit()
        let next = providerProfiles.first { $0.id != draft.activeProfileID }?.id
        guard let next else { return }
        let removed = draft.activeProfileID
        _ = draft.selectProfile(next)
        _ = draft.removeProfile(removed)
        draft.configureModelProvider()
        mainKey = keyEdits[draft.mainConnection.keyAccount] ?? ""
        mainResult = ""
    }
    private var permissions: some View {
        FeatureCenter(model: model) { showDailySetup = true }
    }
    var dataSettings: some View {
        VStack(spacing: 12) {
            LocalDataSettingsView(model: model)
            card {
                VStack(spacing: 6) {
                    destination(.permissions, "hand.raised")
                    destination(.privacy, "doc.text")
                }
            }
        }
    }
    func preferenceToggle(_ title: String, value: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).controlSize(.small).accessibilityLabel(title)
        }
    }
    func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14, content: content).padding(16).frame(
            maxWidth: .infinity, alignment: .leading
        )
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 19)).overlay(
            RoundedRectangle(cornerRadius: 19).strokeBorder(.primary.opacity(0.06), lineWidth: 0.5))
    }
    func entry(_ title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            TextField(placeholder, text: text).textFieldStyle(.plain).font(.system(size: 12)).padding(10)
                .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9)).accessibilityLabel(title)
        }
    }
    func keyEntry(_ title: String, value: Binding<String>, account: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            SecureField(
                savedKeyAccounts.contains(account) ? "Saved key — enter to replace" : "Enter API key", text: value
            ).textFieldStyle(.plain).font(.system(size: 12)).padding(10)
                .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9)).accessibilityLabel(title)
        }
    }
    func testButton(_ which: String, title: String) -> some View {
        Button {
            test(which)
        } label: {
            HStack(spacing: 6) {
                if testing == which { ProgressView().controlSize(.mini) }
                Text(testing == which ? "Connecting…" : title)
            }
        }.disabled(!testing.isEmpty || !(which == "main" ? draft.main.isConfigured : draft.fast.isConfigured))
            .controlSize(.small)
    }
    func rememberKeyEdit() {
        draft.storeActiveProfile()
        if draft.decisionKeyReference == nil, !fastKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            keyEdits[draft.fastKeyAccount] = fastKey
        }
        if !mainKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            keyEdits[draft.mainConnection.keyAccount] = mainKey
        }
    }
    func restorePreviousProfiles() {
        let panel = NSOpenPanel()
        panel.title = "Restore Ferrila profiles"
        panel.message = "Choose the previous installation’s Library folder to restore model profiles and saved API keys. Existing saved keys are kept."
        panel.prompt = "Restore"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = ModelProfileRecovery.previousLibrary
        panel.begin { response in
            guard response == .OK, let library = panel.url else { return }
            let accessed = library.startAccessingSecurityScopedResource()
            defer { if accessed { library.stopAccessingSecurityScopedResource() } }
            do {
                let snapshot = try ModelProfileRecovery.read(library: library)
                try persistKeyEdits()
                if !fastKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try SecretStore.save(fastKey.trimmingCharacters(in: .whitespacesAndNewlines), account: draft.fastKeyAccount)
                    fastKey = ""
                }
                let result = try ModelProfileRecovery.restore(snapshot, into: draft, store: SecretStore.store)
                draft.applyModels(from: result.settings)
                model.settings.applyModels(from: result.settings)
                model.settings.save()
                savedKeyAccounts = result.savedAccounts
                mainKey = ""
                mainResult = ""
                fastResult = ""
                modelNotice = "Restored \(result.profiles) profiles and available saved keys."
            } catch { modelNotice = error.localizedDescription }
        }
    }
    func persistKeyEdits() throws {
        rememberKeyEdit()
        if model.isLiveTest { return }
        for (account, key) in keyEdits {
            try SecretStore.save(key.trimmingCharacters(in: .whitespacesAndNewlines), account: account)
            savedKeyAccounts.insert(account)
        }
        keyEdits = [:]
        mainKey = ""
        fastKey = ""
    }
    func switchProfile(_ id: String) {
        rememberKeyEdit()
        guard draft.selectProfile(id) else { return }
        draft.configureModelProvider()
        fastKey = keyEdits[draft.fastKeyAccount] ?? ""
        mainKey = keyEdits[draft.mainConnection.keyAccount] ?? ""
        mainResult = ""
        modelNotice = "Save to use this profile"
    }
    func save() {
        do {
            rememberKeyEdit()
            draft.configureModelProvider()
            try draft.main.options.validate()
            for profile in draft.profiles where profile.id != draft.activeProfileID {
                try profile.endpoint.options.validate()
            }
            try persistKeyEdits()
            model.settings.applyModels(from: draft)
            if !model.isLiveTest { model.settings.save() }
            modelNotice = "Saved"
            model.checkStartupReadiness()
        } catch { modelNotice = error.localizedDescription }
    }
    func test(_ which: String) {
        rememberKeyEdit()
        draft.configureModelProvider()
        let connection =
            which == "main"
            ? draft.mainConnection : ModelConnection(endpoint: draft.fast, keyAccount: draft.fastKeyAccount)
        let enteredKey = keyEdits[connection.keyAccount] ?? ""
        let decisionAPI = draft.decisionAPI
        let combinedGPT = which == "main" && draft.modelProvider == .gpt
        let decisionEndpoint = draft.fast
        testing = which
        Task {
            defer { testing = "" }
            do {
                try connection.endpoint.options.validate()
                let key =
                    enteredKey.isEmpty
                    ? try await connection.loadKey() : enteredKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if which == "main" {
                    let tool = ToolSchema.function(
                        "connection_check", "Confirm tool support", ["ok": ["type": "boolean"]], required: ["ok"])
                    let response = try await ModelClient.complete(
                        endpoint: connection.endpoint, key: key,
                        messages: [["role": "user", "content": "Call connection_check with ok=true."]], tools: [tool],
                        reasoning: false, requiredTool: "connection_check")
                    let raw = try StructuredResponse.arguments(response, named: "connection_check", allowJSON: false)
                    guard let result = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                        result["ok"] as? Bool == true
                    else { throw AppError.message("Connected, but the model did not confirm tool support.") }
                    if combinedGPT {
                        do {
                            let result = try await DecisionClient.judge(
                                endpoint: decisionEndpoint, api: .openAI, key: key,
                                state: ["category": "audio", "playing": true],
                                questions: ["audio": "Is audio currently playing?"])
                            guard result["audio"] != nil else { throw AppError.message("Unexpected Decisions response") }
                            if draft.main == connection.endpoint { mainResult = "Model and Decisions connected" }
                        } catch {
                            if draft.main == connection.endpoint {
                                mainResult = "Model connected. Decisions: " + error.localizedDescription
                            }
                        }
                    } else if draft.main == connection.endpoint { mainResult = "Connected with tool support" }
                } else {
                    let result = try await DecisionClient.judge(
                        endpoint: connection.endpoint, api: decisionAPI, key: key, state: ["category": "audio", "playing": true],
                        questions: ["audio": "Is audio currently playing?"])
                    if draft.fast == connection.endpoint && draft.decisionAPI == decisionAPI {
                        fastResult = result["audio"] == nil ? "Unexpected response format" : "Connected"
                    }
                }
            } catch {
                if which == "main", draft.main == connection.endpoint {
                    mainResult = error.localizedDescription
                } else if which == "fast", draft.fast == connection.endpoint, draft.decisionAPI == decisionAPI {
                    fastResult = error.localizedDescription
                }
            }
        }
    }
}

private struct ReminderTonePicker: NSViewRepresentable {
    let label: String
    let persistence: ReminderPersistence
    @Binding var selection: ReminderSound

    final class Coordinator: NSObject {
        var selection: Binding<ReminderSound>
        init(_ selection: Binding<ReminderSound>) { self.selection = selection }

        @objc func choose(_ sender: NSMenuItem) {
            guard let raw = sender.representedObject as? String, let tone = ReminderSound(rawValue: raw) else { return }
            selection.wrappedValue = tone
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($selection) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        picker.controlSize = .small
        picker.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        picker.identifier = NSUserInterfaceItemIdentifier("sound-" + persistence.rawValue)
        picker.setAccessibilityLabel(label)
        picker.autoenablesItems = false
        for tone in ReminderSound.choices(for: persistence, selected: selection) {
            picker.addItem(withTitle: tone.title)
            let item = picker.lastItem
            item?.representedObject = tone.rawValue
            item?.target = context.coordinator
            item?.action = #selector(Coordinator.choose(_:))
        }
        return picker
    }

    func updateNSView(_ picker: NSPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        picker.selectItem(withTitle: selection.title)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: nsView.intrinsicContentSize)
    }
}

private struct RevealExpandedControls: NSViewRepresentable {
    final class Anchor: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        private var reveal: Task<Void,Never>?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reveal?.cancel()
            guard window != nil else { return }
            reveal = Task { @MainActor [weak self] in
                for _ in 0..<30 {
                    try? await Task.sleep(for:.milliseconds(16))
                    guard !Task.isCancelled, let self, self.window != nil else { return }
                    guard let scroll = self.enclosingScrollView, let document = scroll.documentView,
                          !self.bounds.isEmpty else { continue }
                    let target = self.convert(self.bounds,to:document)
                    guard document.bounds.contains(target) else { continue }
                    if scroll.documentVisibleRect.contains(target) { return }
                    document.scrollToVisible(target.insetBy(dx:0,dy:-8))
                }
            }
        }
    }
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}
}
