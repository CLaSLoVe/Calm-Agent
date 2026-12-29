import Combine
import SwiftUI
import WebKit

struct LocalDataSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var webSize = "…"
    @State private var pendingClear: LocalDataKind?
    @State private var clearing: LocalDataKind?
    @State private var notice = ""
    @State private var exportJob: Task<Void, Never>?
    @State private var reviewingMemory = false
    @State private var resetPredictions = false

    @State private var confirmingReset = false
    @State private var resetApp = false
    private var language: CommandBarLanguage { .init(interfaceLanguage:model.settings.preferredInterfaceLanguage) }
    private var resetAvailable: Bool {
        model.canClearLocalData && model.workJobs.isEmpty && model.journalQueue.isEmpty && clearing == nil
    }

    @State private var managing = false
    @Environment(\.colorScheme) private var scheme
    private var ink: Color { CalmVisualStyle.tint(model.settings.theme.color, scheme:scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if confirmingReset {
                resetConfirmation
            } else {
                HStack(spacing:12) {
                    Text(reviewingMemory ? language.text("已保存的记忆","Saved memory") : language.text("本地数据","Local data"))
                        .font(.system(size:16,weight:.semibold,design:.rounded))
                    Spacer()
                    Button(reviewingMemory ? language.text("完成","Done") : language.text("查看记忆","Review memory")) {
                        managing = false
                        reviewingMemory.toggle()
                    }
                    .font(.system(size:12,weight:.medium)).foregroundStyle(ink)
                    .accessibilityIdentifier("review-saved-memory")
                    if !reviewingMemory {
                        Button {
                            managing.toggle()
                        } label: {
                            Image(systemName:"ellipsis").font(.system(size:14,weight:.semibold))
                                .frame(width:28,height:26)
                                .background(managing ? Color.primary.opacity(0.07) : .clear,in:Capsule())
                                .contentShape(Rectangle())
                        }.foregroundStyle(.secondary).help(language.text("管理记忆","Manage memory"))
                        .accessibilityLabel(language.text("管理记忆","Manage memory"))
                        .accessibilityIdentifier("manage-agent-memory")
                    }
                }.buttonStyle(.plain)
                if reviewingMemory {
                    SavedMemoryList(model:model,interfaces:model.interfaceMemory)
                } else if managing {
                    VStack(spacing:0) {
                        option(language.text("重置个性化偏好…","Reset personalization…"), icon:"slider.horizontal.3", id:"reset-personalization") {
                            resetPredictions = true
                        }
                        Divider().opacity(0.35).padding(.leading,40)
                        option(language.text("清除全部 Agent 记忆…","Clear all agent memory…"), icon:"eraser", id:"clear-agent-memory") {
                            resetApp = false
                            confirmingReset = true
                            managing = false
                        }.disabled(!resetAvailable)
                        Divider().opacity(0.35).padding(.leading,40)
                        option("Reset App…",icon:"arrow.counterclockwise",id:"reset-app") {
                            resetApp = true
                            confirmingReset = true
                            managing = false
                        }.disabled(!resetAvailable)
                    }
                    .confirmationDialog(language.text("重置指令、排序和窗口偏好？","Reset learned commands, task ranking and window preferences?"),
                        isPresented:$resetPredictions,titleVisibility:.visible) {
                        Button(language.text("重置","Reset"),role:.destructive) {
                            model.resetPersonalization()
                            managing = false
                            notice = language.text("已重置个性化偏好。","Personalization reset.")
                        }
                        Button(language.text("取消","Cancel"),role:.cancel) {}
                    }
                } else {
                    VStack(spacing:0) {
                        ForEach(LocalDataKind.allCases) { kind in
                            if kind != .interfaces { Divider().opacity(0.35).padding(.leading,40) }
                            row(kind)
                        }
                        Divider().opacity(0.35).padding(.leading,40)
                        Button {
                            guard exportJob == nil, !model.exportingContent else { return }
                            exportJob = Task { @MainActor in
                                defer { exportJob = nil }
                                do {
                                    let folder = try await AgentMemoryReset.desktop.userContent(model)
                                    guard !Task.isCancelled, !model.operationPrompts.isClosing,
                                          model.settingsWindow?.isVisible == true else { return }
                                    if !NSWorkspace.shared.open(folder) { notice = "Could not open the folder." }
                                } catch is CancellationError {
                                } catch { notice = error.localizedDescription }
                            }
                        } label: {
                            HStack(spacing:12) {
                                Image(systemName:"folder").font(.system(size:16)).frame(width:28).foregroundStyle(.secondary)
                                Text(language.text("生成文件与附件","Generated files and attachments")).font(.system(size:12,weight:.medium))
                                Spacer()
                                HStack(spacing:5) {
                                    Text(model.exportingContent ? language.text("正在整理…","Preparing…") : language.text("在 Finder 中显示","Reveal in Finder"))
                                    Image(systemName:"arrow.up.right").font(.system(size:9,weight:.semibold))
                                }.font(.system(size:11,weight:.medium)).foregroundStyle(ink)
                            }.padding(.vertical,13).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("reveal-agent-files")
                            .disabled(clearing != nil || model.exportingContent)
                            .onDisappear { exportJob?.cancel() }
                    }
                }
            }
            if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(19).frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 19))
        .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(.primary.opacity(0.06), lineWidth: 0.5))
        .task { model.resumePendingConversationClear(); await refreshSizes() }
        .confirmationDialog(
            language.text("清除\(pendingClear?.chineseTitle ?? "数据")？","Clear \(pendingClear?.title.lowercased() ?? "data")?"),
            isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }),
            titleVisibility: .visible, presenting: pendingClear
        ) { kind in
            Button(language.text("清除",kind == .interfaces ? "Clear & reset" : "Clear"), role: .destructive) {
                pendingClear = nil
                clearing = kind
                Task {
                    let cleared = await model.clearLocalData(kind)
                    notice =
                        cleared
                        ? language.text("已清除\(kind.chineseTitle)。",kind == .interfaces ? "Saved interfaces reset." : "\(kind.title) cleared.")
                        : (model.canClearLocalData ? language.text("清理未完成，请重试。","Could not finish clearing local data. Try again.")
                           : language.text("请等待当前请求结束后重试。","Wait for the current request to finish, then try again."))
                    await refreshSizes()
                    clearing = nil
                }
            }
            Button(language.text("取消","Cancel"), role: .cancel) { pendingClear = nil }
        } message: { kind in
            Text(language.text(kind.chineseConfirmation,kind.confirmation))
        }
    }

    private func option(_ title:String, icon:String, id:String, action:@escaping () -> Void) -> some View {
        Button(action:action) {
            HStack(spacing:12) {
                Image(systemName:icon).frame(width:28).foregroundStyle(.secondary)
                Text(title).font(.system(size:13,weight:.medium))
                Spacer()
                Image(systemName:"chevron.right").font(.system(size:10,weight:.medium)).foregroundStyle(.tertiary)
            }.frame(minHeight:42).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier(id)
    }

    private var resetConfirmation: some View {
        VStack(alignment:.leading,spacing:16) {
            Text(resetApp ? "Reset App?" : "Clear agent memory?")
                .font(.system(size:18,weight:.semibold,design:.rounded))
            Grid(alignment:.leading, horizontalSpacing:16, verticalSpacing:9) {
                GridRow {
                    Text(language.text("清除","Clear")).foregroundStyle(.secondary)
                    Text(language.text("任务、对话和使用记录","Tasks, conversations and learned history"))
                }
                GridRow {
                    Text(language.text("保留","Keep")).foregroundStyle(.secondary)
                    Text("Settings and sign-ins")
                }
                if resetApp {
                    GridRow {
                        Text("Restore").foregroundStyle(.secondary)
                        Text("All built-in cards with default settings")
                    }
                }
                GridRow {
                    Text("Finder").foregroundStyle(.secondary)
                    Text(language.text("生成的工具、文件和附件单独保存","Generated tools, files and attachments stay on disk"))
                }
            }.font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
            HStack(spacing:18) {
                Spacer()
                Button(language.text("取消","Cancel")) { confirmingReset = false }
                    .font(.system(size:12,weight:.medium)).foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction).accessibilityIdentifier("cancel-agent-reset")
                Button(role:.destructive) {
                    guard resetAvailable, model.preferences === UserDefaults.standard,
                          !model.isLiveTest, !MemoryDatabase.runsChecks else { return }
                    do { try AgentMemoryReset.desktop.quitAndClear(resetApp:resetApp) }
                    catch { notice = error.localizedDescription }
                } label: {
                    Text(resetApp ? "Reset and quit" : "Clear and quit").font(.system(size:12,weight:.semibold))
                        .foregroundStyle(scheme == .dark ? Color.black : .white)
                        .padding(.horizontal,14).frame(height:30)
                        .background(scheme == .dark ? Color(white:0.85) : Color(white:0.22),in:RoundedRectangle(cornerRadius:8))
                }.disabled(!resetAvailable).accessibilityIdentifier("confirm-agent-reset")
            }.buttonStyle(.plain).padding(.top,4)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func row(_ kind: LocalDataKind) -> some View {
        HStack(spacing: 12) {
            Image(systemName: kind.symbol).font(.system(size: 16, weight: .regular))
                .foregroundStyle(.secondary).frame(width: 28)
            VStack(alignment: .leading, spacing: 5) {
                Text(language.text(kind.chineseTitle,kind.title)).font(.system(size: 12, weight: .medium))
                Text(language.text(kind.chineseDetail,kind.detail)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            Text(kind == .web ? webSize : LocalDataSize.label(model.storedBytes(for: kind)))
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                .fixedSize().accessibilityLabel("\(kind.title) size")
                .accessibilityValue(kind == .web ? webSize : LocalDataSize.label(model.storedBytes(for: kind)))
            Button {
                pendingClear = kind
            } label: {
                if clearing == kind {
                    ProgressView().controlSize(.mini).frame(width: 28, height: 28)
                } else {
                    Image(systemName: "trash").font(.system(size: 12)).frame(width: 28, height: 28).contentShape(
                        Rectangle())
                }
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .disabled(clearing != nil || !model.canClearLocalData)
            .help(
                model.canClearLocalData
                    ? "Clear \(kind.title.lowercased())…" : "Available after the current request finishes"
            )
            .accessibilityLabel("Clear \(kind.title.lowercased())")
            .accessibilityIdentifier("clear-data-\(kind.rawValue)")
        }.padding(.vertical, 12)
    }

    private func refreshSizes() async {
        let records: [WKWebsiteDataRecord] = await withCheckedContinuation { continuation in
            model.browser.siteData.fetchDataRecords(
                ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
            ) { continuation.resume(returning: $0) }
        }
        let estimate = await Task.detached(priority: .utility) { LocalDataSize.webCacheBytes() }.value
        guard !Task.isCancelled else { return }
        if let estimate {
            webSize = "≈ " + LocalDataSize.label(estimate)
        } else {
            webSize = records.isEmpty ? "0 B" : "Unavailable"
        }
    }
}

private struct SavedMemoryList: View {
    @ObservedObject var model: AppModel
    @ObservedObject var interfaces: InterfaceMemory
    @State private var confirming: String?
    @State private var notice = ""

    var body: some View {
        let preferences = interfaces.cardRules.map { rule in
            MemoryListItem(id: "card/" + rule.subject, kind: .card(rule), title: rule.instruction,
                           detail: rule.subject, updated: nil)
        }
        let tasks = model.taskMemoryItems
        let sites = model.siteMemoryItems
        VStack(alignment: .leading, spacing: 14) {
            if preferences.isEmpty && tasks.isEmpty && sites.isEmpty {
                Text("No saved memory").font(.callout).foregroundStyle(.secondary)
            }
            group("Card preferences", preferences)
            group("Task memory", tasks)
            group("Website experience", sites)
            if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func group(_ title: String, _ items: [MemoryListItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary).padding(.bottom, 5)
                ForEach(items.sorted { ($0.updated ?? .distantPast) > ($1.updated ?? .distantPast) }) { item in
                    Divider().opacity(0.35)
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title).font(.system(size: 13, weight: .medium))
                            Text(item.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                            if let updated = item.updated {
                                Text(updated.formatted(date: .abbreviated, time: .shortened))
                                    .font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        if confirming == item.id {
                            Button("Cancel") { confirming = nil }
                                .controlSize(.small)
                            Button("Forget", role: .destructive) {
                                let deleted: Bool
                                switch item.kind {
                                case .task: deleted = model.removeTaskMemoryItem(item.id)
                                case .site: deleted = model.removeSiteMemoryItem(item.id)
                                case .card(let rule): deleted = (try? interfaces.forget(rule)) != nil
                                }
                                confirming = nil
                                notice = deleted ? "" : "Could not forget this memory."
                            }
                            .controlSize(.small)
                            .accessibilityIdentifier("confirm-forget-\(item.id)")
                        } else {
                            Button {
                                confirming = item.id
                            } label: {
                                Image(systemName: "trash").frame(width: 28, height: 28).contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(.secondary)
                                .help("Forget this memory")
                                .accessibilityLabel("Forget \(item.title)")
                                .accessibilityIdentifier("forget-\(item.id)")
                        }
                    }.padding(.vertical, 9)
                }
            }
        }
    }
}


extension AppModel {
    func resetPersonalization() {
        predictionEngine.reset()
        presentationMemory.reset()
        taskRanking.reset()
    }
}

struct PrivacyNotice: View {
    let chinese: Bool
    private static let sections: [String] = {
        guard let url = Bundle.main.url(forResource: "PRIVACY", withExtension: "md"),
              let policy = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return policy.components(separatedBy: "\n## ")
    }()

    static func paragraphs(chinese: Bool) -> [String] {
        let title = chinese ? "中文" : "English"
        guard let section = sections.first(where: { $0.hasPrefix(title + "\n") }) else { return [] }
        return section.split(separator: "\n").dropFirst().map(String.init)
    }

    var body: some View {
        let paragraphs = Self.paragraphs(chinese: chinese)
        VStack(alignment: .leading, spacing: 16) {
            if paragraphs.isEmpty {
                Text("Privacy policy unavailable.")
            }
            ForEach(paragraphs.indices, id: \.self) { index in
                Text(LocalizedStringKey(paragraphs[index]))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 13)).lineSpacing(4).textSelection(.enabled)
        .padding(.horizontal, 6).padding(.bottom, 12)
        .accessibilityIdentifier("privacy-notice")
    }
}

struct DailyPermissionSetup: View {
    @ObservedObject var model: AppModel
    var requiresKey = false
    let finish: () -> Void
    @Environment(\.colorScheme) private var systemScheme
    @State private var configured = false
    @State private var apiKey = ""
    @State private var keyError: String?
    @State private var verification: Task<Void, Never>?
    @FocusState private var editingKey: Bool

    private func label(_ zh: String, _ en: String) -> String {
        model.settings.commandBarLanguage.text(zh, en)
    }

    private var pendingKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canContinue: Bool { !requiresKey || model.hasVerifiedModelKey }
    private var retrySavedKey: Bool {
        pendingKey.isEmpty && !model.settings.needsDefaultModel &&
            model.modelKeyIssue != .missing && model.modelKeyIssue != .authentication
    }

    private func verifyKey() {
        guard verification == nil, !canContinue, !pendingKey.isEmpty || retrySavedKey else { return }
        let draft = model.settings.modelSettingsDraft
        guard draft.modelProvider == .gpt else { model.openModelSettings(); return }
        let edits = pendingKey.isEmpty ? [:] : [draft.mainConnection.keyAccount: pendingKey]
        keyError = nil
        verification = Task {
            defer { verification = nil }
            do {
                try await model.verifyAndSaveModelSettings(draft, edits: edits)
                apiKey = ""
                editingKey = false
            } catch {
                guard !Task.isCancelled else { return }
                keyError = error.localizedDescription
                editingKey = true
            }
        }
    }

    private func finishSetup() {
        guard canContinue else { return }
        finish()
    }

    private var keyStatus: String {
        if let keyError { return keyError }
        if pendingKey.isEmpty, let issue = model.modelKeyIssue { return issue.localizedDescription }
        return label("验证后才能使用", "Required to continue")
    }

    private var keySetup: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("OpenAI API Key").font(.system(size: 16, weight: .semibold, design: .rounded))
                Spacer()
                if model.hasVerifiedModelKey {
                    Label(label("已验证", "Verified"), systemImage: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(.tint)
                        .accessibilityIdentifier("setup-key-verified")
                } else if verification == nil {
                    Text(keyStatus).font(.system(size: 12)).foregroundStyle(.secondary)
                        .accessibilityIdentifier("setup-key-status")
                }
            }
            if !model.hasVerifiedModelKey {
                HStack(spacing: 10) {
                    SecureField(retrySavedKey ? label("输入新密钥或重试已存密钥", "Enter a new key or retry saved key") :
                                label("粘贴 API Key", "Paste your API key"), text: $apiKey)
                        .textFieldStyle(.plain).font(.system(size: 13)).padding(.horizontal, 12).frame(height: 34)
                        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.tint.opacity(editingKey ? 0.7 : 0.18)))
                        .focused($editingKey)
                        .accessibilityLabel("OpenAI API Key").accessibilityIdentifier("setup-api-key")
                        .onChange(of: apiKey) { _, _ in keyError = nil }
                        .onSubmit { verifyKey() }
                    Button(action: verifyKey) {
                        Text(verification != nil ? label("验证中…", "Verifying…") :
                            retrySavedKey ? label("重试", "Retry") : label("验证并保存", "Verify & save"))
                            .frame(minWidth: 82)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(pendingKey.isEmpty && !retrySavedKey)
                    .accessibilityIdentifier("setup-save-key")
                }.disabled(verification != nil)
            }
        }
    }

    var body: some View {
        let scheme = model.settings.appearance.scheme ?? systemScheme
        let catalog = model.featureCatalog
        VStack(alignment: .leading, spacing: 10) {
            Text(label("设置 ", "Set up ") + FerrilaEdition.name)
                .font(.system(size: 21, weight: .semibold, design: .rounded))
            if requiresKey { keySetup.padding(.bottom, 4) }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    CapsulePreferences(model: model)
                    Divider()
                    Text(label("日常权限", "Everyday permissions"))
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                    FeatureRows(model: model, features: catalog.everyday, preview: !configured)
                        .animation(CalmMotion.layout(reduced: model.motionReduced), value: configured)
                }.padding(.trailing, 5)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if configured { Task { await model.refreshSystemPermissions() } }
            }
            Divider()
            if !configured {
                Text(label("macOS 会分别确认所需权限。授权长期有效，可在设置中撤销。Computer Use（实验性）单独开启，接管前仍会询问。",
                           "macOS asks for each permission. Change access anytime in Settings. Computer Use is separate and always asks before taking control."))
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 16) {
                Spacer()
                if configured {
                    Button(label("完成", "Done"),
                           action: finishSetup).buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("finish-daily-permissions")
                } else if model.configuringPermissions {
                    ProgressView().controlSize(.small)
                    Text(label("正在配置…", "Setting up…"))
                } else {
                    Button(label("稍后设置权限", "Skip permissions"),
                           action: finishSetup)
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityIdentifier("skip-daily-permissions")
                    Button(label("启用日常权限", "Enable everyday permissions")) {
                        guard canContinue else { return }
                        Task {
                            await catalog.configureEveryday(in: model)
                            configured = true
                        }
                    }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("enable-daily-permissions")
                }
            }.controlSize(.large).frame(height: 36).disabled(!canContinue)
                .animation(CalmMotion.animation(reduced: model.motionReduced), value: configured)
                .animation(CalmMotion.animation(reduced: model.motionReduced), value: model.configuringPermissions)
        }
        .padding(.horizontal, 28).padding(.vertical, 22).frame(width: 520, height: 710, alignment: .topLeading)
        .background(CalmVisualStyle.windowFill(scheme))
        .tint(CalmVisualStyle.tint(model.settings.theme.color, scheme: scheme))
        .environment(\.calmReducedMotion, model.motionReduced)
        .environment(\.colorScheme, scheme)
        .preferredColorScheme(model.settings.appearance.scheme)
        .onAppear {
            model.markPermissionsReviewed()
            editingKey = requiresKey && !model.hasVerifiedModelKey
        }
        .onDisappear {
            verification?.cancel()
            apiKey = ""
        }
    }
}
