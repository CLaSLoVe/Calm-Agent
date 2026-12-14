import Combine
import AppKit
import SwiftUI

@MainActor
struct AccessFeature: Identifiable {
    enum Group { case everyday, advanced }

    let id: String
    let symbol: String
    let title: String
    let detail: String
    let group: Group
    let permissions: [SystemAccess]
    let setting: Binding<Bool>?
    let prerequisite: String?
    let issue: String?

    init(_ id: String, _ symbol: String, _ title: String, _ detail: String,
         group: Group = .advanced, permissions: [SystemAccess] = [],
         setting: Binding<Bool>? = nil, prerequisite: String? = nil, issue: String? = nil) {
        self.id = id
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.group = group
        self.permissions = permissions
        self.setting = setting
        self.prerequisite = prerequisite
        self.issue = issue
    }
}

enum SystemAccess: String, CaseIterable {
    case camera, microphone, calendar, automation, accessibility, selectionReader

    @MainActor
    func state(in model: AppModel) -> AccessReadiness {
        switch self {
        case .camera:
            switch model.cameraStatus {
            case .permissionNeeded: return .permissionNeeded
            case .projectApproval: return .ready
            case .denied: return .blocked
            case .restricted: return .unavailable(model.userText("系统策略限制","Restricted by policy"))
            case .noHardware: return .unavailable(model.userText("没有摄像头","No camera"))
            case .unavailable: return .unavailable(model.userText("设备暂不可用","Device unavailable"))
            }
        case .microphone: return model.microphoneReadiness
        case .calendar: return model.calendarAccessEnabled ? model.calendarReadiness : .off
        case .accessibility: return AXIsProcessTrusted() ? .ready : .blocked
        case .selectionReader: return model.selectionReadiness
        case .automation: return .unchecked
        }
    }

    @MainActor
    func request(in model: AppModel) async {
        switch self {
        case .camera: await model.requestCameraAccess()
        case .microphone: _ = await model.requestMicrophone()
        case .calendar:
            if !model.calendarAccessEnabled { model.enableCalendarOnNextUse() }
            _ = await model.requestCalendarAccess(interactive: true)
        case .accessibility:
            if !model.isLiveTest && !AXIsProcessTrusted() {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
        case .selectionReader:
            await model.refreshSelectionAccess(prompt: true)
        case .automation: break
        }
    }

    var settingsPane: String { pane(for: .unchecked) }

    func pane(for state: AccessReadiness) -> String {
        switch self {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .accessibility, .selectionReader: "Accessibility"
        case .automation: "Automation"
        case .calendar: state == .blocked || state == .permissionNeeded ? "Automation" : "Calendars"
        }
    }
}

@MainActor
struct FeatureCatalog {
    let features: [AccessFeature]
    var everyday: [AccessFeature] { features.filter { $0.group == .everyday } }
    var advanced: [AccessFeature] { features.filter { $0.group == .advanced } }
    var permissions: [SystemAccess] {
        var required = Set(features.flatMap(\.permissions))
        if required.contains(.calendar) { required.insert(.automation) }
        return SystemAccess.allCases.filter(required.contains)
    }

    func distinctPermissions(host: AccessReadiness, reader: AccessReadiness) -> [SystemAccess] {
        let all = permissions
        guard all.contains(.accessibility), host == reader else { return all }
        return all.filter { $0 != .selectionReader }
    }

    func configureEveryday(in model: AppModel) async {
        await configure(in: model, everydayOnly: true)
    }

    func requestAllPermissions(in model: AppModel) async {
        await configure(in: model, everydayOnly: false)
    }

    private func configure(in model: AppModel, everydayOnly: Bool) async {
        guard !model.configuringPermissions, !Task.isCancelled else { return }
        model.configuringPermissions = true
        defer { model.configuringPermissions = false }
        let scope = everydayOnly ? FeatureCatalog(features: everyday) : self
        if everydayOnly {
            model.markPermissionsReviewed()
            for feature in scope.features {
                if let setting = feature.setting, !setting.wrappedValue { setting.wrappedValue = true }
            }
        }
        await model.refreshSelectionAccess()
        for permission in scope.permissions {
            guard !Task.isCancelled else { return }
            if permission.state(in: model) != .ready { await permission.request(in: model) }
        }
        if !everydayOnly {
            for item in MacPrivacy.allCases where item.info.route == .prompt {
                guard !Task.isCancelled else { return }
                await item.request(model)
            }
        }
    }
}

extension AppModel {
    var selectionPermission: SystemAccess { SelectionClient.installed ? .selectionReader : .accessibility }

    func refreshSelectionAccess(prompt: Bool = false) async {
        guard SelectionClient.enabled, SelectionClient.installed, !isLiveTest else { return }
        do {
            let allowed = try await SelectionClient.accessibility(prompt: prompt)
            if !Task.isCancelled { selectionReadiness = allowed ? .ready : .blocked }
        } catch {
            if !Task.isCancelled { selectionReadiness = .unavailable(error.localizedDescription) }
        }
    }

    var codexHandoffEnabled: Bool {
        get { preferences.bool(forKey:"codex.outbound.enabled") }
        set { objectWillChange.send(); preferences.set(newValue,forKey:"codex.outbound.enabled") }
    }
    var featureCatalog: FeatureCatalog {
        let language = settings.commandBarLanguage
        let text = language.text
        let engine = predictionEngine
        var entries: [AccessFeature] = [
            AccessFeature("camera-preview","camera",text("摄像头","Camera"),
                text("在项目内确认后取景、拍照和保存。","Confirm in the project to preview, take and save photos."),
                permissions:[.camera]),
            AccessFeature("routine-app-access", "macwindow.on.rectangle",
                text("打开应用与整理窗口", "Open apps and arrange windows"),
                text("按指令打开、切换应用。调整窗口需要辅助功能。",
                     "Open and switch apps on request. Arranging windows needs Accessibility."),
                group: .everyday, permissions: [.accessibility],
                setting: Binding(get: { self.routineAccess }, set: { self.routineAccess = $0 })),
            AccessFeature("prediction-learning", "sparkles",
                text("个性化预判", "Personalized suggestions"),
                text("根据近期操作和使用习惯推荐下一步。", "Suggest next steps from recent actions and habits."),
                group: .everyday, setting: Binding(get: { engine.enabled }, set: { engine.enabled = $0 }))
        ]
        if supportsCloudPrediction {
            entries.append(AccessFeature("cloud-command-completion", "cloud",
                text("云端补全", "Cloud autocomplete"),
                text("OpenAI 可接收最多 160 字输入及任务、使用情况，可能收费。",
                     "OpenAI can receive up to 160 typed characters, task context and usage signals. Charges may apply."),
                group: .everyday, setting: Binding(get: { engine.cloudCompletionEnabled }, set: { engine.cloudCompletionEnabled = $0 }),
                prerequisite: engine.enabled ? nil : text("请先启用个性化预判", "Enable personalized suggestions first")))
        }
        if engine.selectionAvailable {
            entries.append(AccessFeature("launcher-external-context", "text.cursor",
                text("读取当前工作内容", "Current app context"),
                text("读取前台应用中选中的文字。", "Read selected text in the active app."),
                group: .everyday, permissions: [selectionPermission],
                setting: Binding(get: { engine.externalContextEnabled }, set: { engine.externalContextEnabled = $0 })))
            if supportsCloudPrediction {
                entries.append(AccessFeature("anticipate-with-selection", "text.viewfinder",
                    text("使用选区提前预判", "Predict ahead with selected text"),
                    text("输入前可向 OpenAI 发送最多 1,200 字选区，提交后可处理完整选区。",
                         "OpenAI can receive up to 1,200 selected characters before typing and the full selection on submission."),
                    group: .everyday, setting: Binding(get: { engine.anticipate }, set: { engine.anticipate = $0 }),
                    prerequisite: engine.enabled && engine.cloudCompletionEnabled ? nil : text("请先启用云端补全", "Enable cloud autocomplete first")))
            } else if let origin = selectionOrigin {
                entries.append(AccessFeature("current-selection-access", "text.quote",
                    text("提交任务时共享选区", "Share selections on submission"), origin,
                    group: .everyday, setting: Binding(get: { self.selectionRecipients.contains(origin) }, set: { allowed in
                        if allowed { self.rememberSelectionAccess(origin) } else { self.revokeSelectionAccess(origin) }
                    })))
            }
        }
        entries.append(AccessFeature("dictation", "mic", text("语音输入", "Dictation"),
            text("按住快捷键时录音，由 OpenAI 转写。", "Hold the shortcut to record. OpenAI transcribes the audio."),
            group: .everyday, permissions: [.microphone]))
        entries.append(AccessFeature("calendar", "calendar", text("日历与日程", "Calendar events"),
            text("通过自动化和日历完整访问查重、创建并核对日程。",
                 "Use Automation and full access to check for duplicates, create and verify events."),
            group: .everyday, permissions: [.calendar]))
        entries.append(AccessFeature("codex-handoff","arrow.up.right.square",
            text("连接 Codex","Connect to Codex"),
            text("允许 Ferrila 将目标和相关上下文交给本机 Codex CLI。","Allow Ferrila to send a goal and relevant context to the local Codex CLI."),
            setting:Binding(get:{ self.codexHandoffEnabled },set:{ self.codexHandoffEnabled = $0 })))
        let connectionIssue: String?
        if settings.allowAgents, case .unavailable(let reason) = connectionReadiness { connectionIssue = reason }
        else { connectionIssue = nil }
        entries.append(AccessFeature("local-agent-connections", "link",
            text("本机 Agent 连接", "Local agent connections"),
            text("允许已连接的 Agent 读取网页、查询历史和控制任务。", "Connected agents can read pages, query history and control tasks."),
            setting: Binding(get: { self.settings.allowAgents }, set: { self.setAgentConnections($0) }), issue: connectionIssue))
        entries.append(AccessFeature("experimental-computer-use", "cursorarrow",
            text("Computer Use（实验性）", "Computer Use (Experimental)"),
            text("接管前逐次确认。macOS 可能另需应用自动化授权。",
                 "Confirm each takeover. macOS may also ask for Automation access to the target app."),
            permissions: [.automation],
            setting: Binding(get: { self.computerUseEnabled }, set: { self.computerUseEnabled = $0 })))
        return FeatureCatalog(features: entries)
    }
}
