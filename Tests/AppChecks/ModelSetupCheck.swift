#if DEBUG
import SwiftUI

@MainActor
enum ModelSetupCheck {
    static var confirmation: [String: Any] {
        ["tool_calls": [["id": "probe", "type": "function", "function": [
            "name": "connection_check", "arguments": #"{"ok":true}"#]]]]
    }

    static func run() async throws -> [String] {
        var checks: [String] = []
        func check(_ ok: Bool, _ message: String) throws { try StateMachineCheck.require(ok, message, &checks) }
        let scope = "orvlet.model-setup." + UUID().uuidString
        let defaults = UserDefaults(suiteName: scope)!
        defer { defaults.removePersistentDomain(forName: scope) }
        defaults.set(true, forKey: AppSettings.permissionsReviewed)
        let focus = BackgroundFocusCheck()
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.appearance = .light
        model.readinessStorageOverride = {}
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(scope)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalCredentials(directory: directory)
        let valid = UUID().uuidString
        model.testCredentials = store
        var probes = 0
        var submissions = 0
        model.commandUnderstandingCheck = { _ in
            submissions += 1
            return #"{"action":"answer","message":"Verified response"}"#
        }
        model.modelKeyProbe = { _, key in
            probes += 1
            guard key == valid else { throw ModelServiceFailure(status: 401, detail: "Denied", retryAfter: false) }
            return confirmation
        }
        model.checkStartupReadiness()
        await model.readinessTask?.value
        try check(model.launchSetup == .apiKey && probes == 0, "Reviewed permissions cannot bypass missing key setup")
        let panel = NSPanel(contentRect: NSRect(x: -16000, y: -16000, width: 520, height: 710),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        AppDelegate.installSettings(in: panel, owner: model, tab: 2, setup: model.launchSetup)
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        model.onModelSettings = { [weak panel, weak model] in
            guard let panel, let model else { return }
            AppDelegate.installSettings(in: panel, owner: model, tab: 1)
        }
        let bar = ShellPanel(contentRect: NSRect(x: -16000, y: -16000, width: CommandBarLayout.width, height: 112),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: CommandWindowView(model: model))
        host.sizingOptions = []
        bar.contentView = host
        bar.orderBack(nil)
        defer { bar.orderOut(nil) }
        model.selectChat(true, restoreFocus: false)
        try await Task.sleep(for: .milliseconds(180))
        let request = "Summarize this week's notes"
        guard let field = model.composerField, bar.makeFirstResponder(field),
              let editor = field.currentEditor() as? NSTextView else { throw AppError.message("Missing command editor") }
        editor.insertText(request, replacementRange: editor.selectedRange())
        try check(model.command == request && field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))),
                  "Return submits the draft from the command field")
        await model.dialogueJob?.value
        bar.setContentSize(NSSize(width:CommandBarLayout.width, height:model.commandWindowHeight))
        try await Task.sleep(for: .milliseconds(180))
        try await SideScreenCheck.snapshot(bar, path: "/tmp/orvlet-key-required.png")
        try check(model.command == request && model.messages.isEmpty && model.commandRuns.isEmpty &&
                  DebugHarness.accessibleElement("command-open-model-settings", in:host) != nil,
                  "An unverified submission keeps its draft and offers a direct Models button before dispatch")
        let revised = "Translate the invitation into French"
        model.command = revised
        model.sendCommand()
        try check(model.showModelKeyPrompt && model.command == revised && submissions == 0 && probes == 0,
                  "Repeated submissions of different commands remain local until verification")
        func press(_ id: String, in view: NSView) async throws {
            guard let button = DebugHarness.accessibleElement(id, in: view) else { throw AppError.message("Missing " + id) }
            _ = button.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
            try await Task.sleep(for: .milliseconds(300))
        }
        try await press("command-open-model-settings", in: host)
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-key-models.png")
        func secureField(_ view: NSView) -> NSSecureTextField? {
            if let field = view as? NSSecureTextField { return field }
            return view.subviews.lazy.compactMap { secureField($0) }.first
        }
        guard let page = panel.contentView, page is NSHostingView<SettingsView>, let secure = secureField(page),
              secure.visibleRect.width > 100 else { throw AppError.message("Models did not open at the key field") }
        try check(!model.commandPanelVisible && model.command == revised && model.messages.isEmpty,
                  "Open Settings replaces existing onboarding with Models and suspends the draft")
        func enter(_ text: String) async throws {
            guard panel.makeFirstResponder(secure), let editor = secure.currentEditor() as? NSTextView else {
                throw AppError.message("Cannot edit Models key")
            }
            editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            try await Task.sleep(for: .milliseconds(130))
            try await press("save-model-settings", in: page)
        }
        try await enter(UUID().uuidString)
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-key-models-rejected.png")
        try check(probes == 1 && !model.hasVerifiedModelKey && model.settings.needsDefaultModel,
                  "Saving an invalid key in Models cannot unlock the command bar")
        try await enter(valid)
        await model.readinessTask?.value
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-key-models-verified.png")
        let account = model.settings.mainConnection.keyAccount
        try check(try store.load(account) == valid && probes == 2 && model.hasVerifiedModelKey &&
                  !model.showModelKeyPrompt && submissions == 0 && model.messages.isEmpty,
                  "Verification unlocks without automatically replaying the command")
        try await enter(UUID().uuidString)
        try check(try store.load(account) == valid && model.hasVerifiedModelKey && probes == 3,
                  "A rejected replacement keeps the working credential")
        model.selectChat(true, restoreFocus: false)
        try await Task.sleep(for: .milliseconds(200))
        try check(model.command == revised, "The original draft returns when the bar reopens")
        model.sendCommand()
        await model.dialogueJob?.value
        try check(submissions == 1, "Only a new submission runs after verification")

        let restarted = AppModel(defaults: defaults)
        restarted.isLiveTest = true
        restarted.testCredentials = store
        restarted.readinessStorageOverride = {}
        restarted.modelKeyProbe = { _, _ in ["content": #"{"ok":true}"#] }
        restarted.checkStartupReadiness()
        await restarted.readinessTask?.value
        try check(restarted.launchSetup == .apiKey && restarted.modelKeyIssue == .unsupported,
                  "Plain JSON without a confirmed tool call cannot verify a saved key")
        restarted.modelKeyProbe = { _, _ in throw ModelServiceFailure(status: 403, detail: "Denied", retryAfter: false) }
        restarted.checkStartupReadiness()
        await restarted.readinessTask?.value
        try check(restarted.launchSetup == .apiKey && restarted.modelKeyIssue == .rejected,
                  "A rejected saved key prompts again despite completed permissions")
        restarted.modelKeyProbe = { _, _ in
            try? await Task.sleep(for: .milliseconds(140))
            return confirmation
        }
        restarted.checkStartupReadiness()
        try await Task.sleep(for: .milliseconds(60))
        restarted.command = request
        restarted.sendCommand()
        try check(!restarted.hasVerifiedModelKey && restarted.command == request && restarted.showModelKeyPrompt,
                  "A pending verification cannot start a command")
        try store.save(UUID().uuidString, account: account)
        await restarted.readinessTask?.value
        try check(!restarted.hasVerifiedModelKey && restarted.launchSetup == .apiKey && !model.canSubmitWithModel(),
                  "Stale results do not approve changed credentials in either session")
        try store.save(valid, account: account)
        restarted.modelKeyProbe = model.modelKeyProbe
        restarted.checkStartupReadiness()
        await restarted.readinessTask?.value
        restarted.selectChat(true, restoreFocus: false)
        restarted.command = request
        var refused = 0
        restarted.commandUnderstandingCheck = { _ in
            refused += 1
            throw ModelServiceFailure(status: 401, detail: "Expired", retryAfter: false)
        }
        restarted.sendCommand()
        await restarted.dialogueJob?.value
        restarted.sendCommand()
        await restarted.dialogueJob?.value
        try check(refused == 1 && !restarted.hasVerifiedModelKey && restarted.command == request &&
                  restarted.showModelKeyPrompt && restarted.dialogue == nil,
                  "A revoked key preserves the current draft and blocks the next request before transmission")

        let transport = AppModel(defaults: defaults)
        transport.isLiveTest = true
        var endpoint = Endpoint(baseURL: "http://127.0.0.1:19244/key-check/v1", model: AcceptanceModel.name)
        endpoint.options.parameters = #"{"service_tier":"default"}"#
        func localConnection() -> ModelConnection { ModelConnection(endpoint: endpoint, keyAccount: "fixture") }
        let verified = try await transport.verifyModelKey("fixture-verified", for: localConnection())
        try check(verified.connection == localConnection(), "The HTTP fixture accepts the key only in the authentication header")
        func rejected(_ key: String, _ expected: ModelKeyIssue) async throws -> Bool {
            do { _ = try await transport.verifyModelKey(key, for: localConnection()); return false }
            catch let issue as ModelKeyIssue { return issue == expected }
        }
        try check(try await rejected("fixture-denied", .rejected), "A provider HTTP 401 cannot verify a key")
        endpoint.options.headers = #"{"Authorization":"Bearer fixture-verified"}"#
        try check(try await rejected("fixture-denied", .authentication), "A fixed header cannot substitute for the entered key")
        endpoint.options.authentication = .none
        try check(try await rejected("fixture-verified", .authentication), "An unauthenticated endpoint cannot bypass key verification")
        try check(!focus.tookFocus, "Key setup leaves the desktop focus unchanged")
        return checks
    }
}
#endif
