#if DEBUG
import SwiftUI

@MainActor
enum SettingsUsageCheck {
    static func run() async throws -> [String] {
        var checks = [String]()
        func check(_ ok: Bool, _ message: String) throws { try StateMachineCheck.require(ok, message, &checks) }
        let focus = BackgroundFocusCheck()
        let suite = "orvlet.setup." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.settings.reduceMotion = false
        model.settings.appearance = .light
        model.sideTasks = (1...6).map { SideTask(kind: .workspace, title: "Note \($0)") }
        try check(model.needsPermissionSetup && model.docked && model.ambientTasks.count == 5,
                  "Fresh profiles dock on the edge with five visible tasks")
        let panel = NSPanel(contentRect: NSRect(x: -16000, y: -16000, width: 520, height: 710),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .aqua)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let credentials = LocalCredentials(directory: directory)
        var connections = 0
        model.readinessStorageOverride = {}
        model.testCredentials = credentials
        let fixture = UUID().uuidString
        model.modelKeyProbe = { _, key in
            connections += 1
            guard key == fixture else { throw ModelServiceFailure(status: 401, detail: "Rejected", retryAfter: false) }
            if connections == 2 { throw URLError(.notConnectedToInternet) }
            return ModelSetupCheck.confirmation
        }
        var finished = false
        try check(model.launchSetup == .apiKey, "The first launch requires a verified key")
        panel.contentView = NSHostingView(rootView: DailyPermissionSetup(model: model, requiresKey: true) { finished = true })
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        func render(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(220))
            panel.contentView?.layoutSubtreeIfNeeded()
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-settings-\(name).png")
        }
        func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
            (root as? T).map { [$0] } ?? root.subviews.flatMap { views($0, type) }
        }
        func segment(_ name: String) async throws {
            for picker in views(panel.contentView!, NSSegmentedControl.self) {
                if let i = (0..<picker.segmentCount).first(where: { picker.label(forSegment: $0) == name }) {
                    picker.selectedSegment = i
                    if picker.sendAction(picker.action, to: picker.target) {
                        try await Task.sleep(for: .milliseconds(100))
                        return
                    }
                }
            }
            throw AppError.message("Missing segment " + name)
        }
        func press(_ name: String) async throws {
            guard let control = DebugHarness.accessibleElement(name, in: panel.contentView!) else {
                throw AppError.message("Missing button " + name)
            }
            _ = control.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
            try await Task.sleep(for: .milliseconds(180))
        }
        try await render("welcome")
        guard let keyField = views(panel.contentView!, NSSecureTextField.self).first else {
            throw AppError.message("First launch is missing the API key field")
        }
        let keyFrame = keyField.convert(keyField.bounds, to: nil)
        try check(keyFrame.minY > panel.contentView!.bounds.height * 0.75 && keyField.visibleRect.width > 180,
                  "First launch shows the secure API key field at the top without scrolling")
        let lists = views(panel.contentView!, NSScrollView.self).filter { $0.contentSize.height > 200 }
        try check(!lists.isEmpty && lists.allSatisfy { ($0.documentView?.bounds.height ?? 0) <= $0.contentSize.height + 1 },
                  "The full permission preview fits below the key entry before granting access")
        func enterKey(_ value: String) async throws {
            guard let field = views(panel.contentView!, NSSecureTextField.self).first,
                  panel.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else {
                throw AppError.message("The setup key field cannot be edited")
            }
            editor.insertText(value, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            try await Task.sleep(for: .milliseconds(120))
        }
        try await enterKey("   ")
        try await press("skip-daily-permissions")
        try await press("enable-daily-permissions")
        try check(!finished && !model.routineAccess && !model.hasVerifiedModelKey && connections == 0,
                  "Blank keys cannot finish or begin requesting permissions")
        try await enterKey(UUID().uuidString)
        try await render("key-entered")
        try check(connections == 0 && model.settings.needsDefaultModel && !FileManager.default.fileExists(atPath: directory.path),
                  "Typing a key sends and persists nothing")
        try await press("setup-save-key")
        try await render("key-rejected")
        try await press("skip-daily-permissions")
        try check(!finished && connections == 1 && !model.hasVerifiedModelKey && !keyField.stringValue.isEmpty &&
                  !FileManager.default.fileExists(atPath: directory.path),
                  "Rejected credentials stay editable and cannot finish setup or reach disk")
        try await enterKey("  " + fixture + "  ")
        try await press("setup-save-key")
        try await render("key-offline")
        try check(connections == 2 && model.settings.needsDefaultModel && !model.hasVerifiedModelKey &&
                  !FileManager.default.fileExists(atPath: directory.path), "Offline verification cannot save or unlock")
        try Data().write(to: directory)
        try await press("setup-save-key")
        try await render("key-storage-error")
        try await press("enable-daily-permissions")
        try check(!finished && connections == 3 && model.settings.needsDefaultModel && !keyField.stringValue.isEmpty &&
                  !model.hasVerifiedModelKey && !model.routineAccess && model.microphoneReadiness == .permissionNeeded,
                  "A verified key still needs a successful save before requesting permissions")
        try FileManager.default.removeItem(at: directory)
        try await press("setup-save-key")
        await model.readinessTask?.value
        model.settings.appearance = .dark
        try await render("key-connected-dark")
        let reopened = AppModel(defaults: defaults)
        reopened.isLiveTest = true
        reopened.testCredentials = credentials
        reopened.readinessStorageOverride = {}
        reopened.modelKeyProbe = model.modelKeyProbe
        let settings = reopened.settings
        let account = settings.mainConnection.keyAccount
        let restored = try credentials.load(account)
        try check(settings.modelProvider == .gpt && settings.main.isConfigured && settings.decisionAPI == .openAI &&
                  settings.fastKeyAccount == account && restored == fixture && connections == 4 &&
                  model.hasVerifiedModelKey && model.mainServiceState == "ready" && !reopened.needsPermissionSetup &&
                  !reopened.routineAccess && !finished && !(defaults.data(forKey: "modelSettings") ?? Data()).contains(Data(fixture.utf8)),
                  "A retry verifies once and saves the shared key outside preferences without granting permissions")
        try check(!reopened.hasVerifiedModelKey, "A new process does not trust a saved key or prior verification flag")
        reopened.checkStartupReadiness()
        await reopened.readinessTask?.value
        try check(reopened.launchSetup == nil && connections == 5, "A successful launch check suppresses repeated setup")
        model.settings.appearance = .light
        try check(views(panel.contentView!, NSSegmentedControl.self).contains { picker in
            (0..<picker.segmentCount).map { picker.label(forSegment: $0) ?? "" } == ["Left", "Right", "Bottom"]
        }, "First launch only offers the three supported edges")
        try await segment("Floating")
        try await segment("Horizontal")
        let slider = DebugHarness.accessibleElement("visible-task-count", in: panel.contentView!)
        let decrease = #selector(NSAccessibilityProtocol.accessibilityPerformDecrement)
        if let slider, slider.responds(to: decrease) { _ = slider.perform(decrease) }
        try await Task.sleep(for: .milliseconds(180))
        try await press("skip-daily-permissions")
        let saved = AppSettings.load(from: defaults)
        try check(try credentials.load(saved.mainConnection.keyAccount) == fixture && finished && connections == 5,
                  "Only a verified key allows skipping the permissions step")
        let visible = model.ambientTasks.count
        panel.contentView = NSHostingView(rootView: DailyPermissionSetup(model: reopened) {})
        try await render("permissions-review")
        try check(views(panel.contentView!, NSSecureTextField.self).isEmpty,
                  "Reviewing permissions later does not prompt for a verified key")
        let otherSuite = suite + ".permissions"
        let otherDefaults = UserDefaults(suiteName: otherSuite)!
        defer { otherDefaults.removePersistentDomain(forName: otherSuite) }
        let other = AppModel(defaults: otherDefaults)
        other.isLiveTest = true
        other.readinessStorageOverride = {}
        other.testCredentials = credentials
        other.modelKeyProbe = { _, _ in ModelSetupCheck.confirmation }
        var done = false
        panel.contentView = NSHostingView(rootView: DailyPermissionSetup(model: other, requiresKey: true) { done = true })
        try await render("other-launch")
        try await enterKey(fixture + "-other")
        try await press("setup-save-key")
        try await press("enable-daily-permissions")
        try await render("key-permissions")
        try await press("finish-daily-permissions")
        let otherSettings = AppSettings.load(from: otherDefaults)
        try check(try credentials.load(otherSettings.mainConnection.keyAccount) == fixture + "-other" &&
                  credentials.load(account) == fixture && other.routineAccess && done,
                  "Enabling permissions after verification leaves other profiles and credentials intact")
        panel.contentView = NSHostingView(rootView: SettingsView(model: model))
        try await render("floating")
        try await segment("Screen edge")
        try await segment("Left")
        try await render("edge")
        try check(model.docked && EdgeParking.restore(defaults).edge == .left, "General settings change mode and edge")
        let now = Date()
        ModelUsage(defaults: defaults).record(model: "other", tier: "default", decisions: false,
            usage: ["input_tokens": 1000, "output_tokens": 200], openAI: false, at: now)
        try await press("settings-advanced")
        try await render("advanced-open")
        do {
            let previous = Diagnostics.storage
            Diagnostics.storage = defaults
            defer { Diagnostics.storage = previous }
            Diagnostics.record("before_clear")
            try await press("settings-clear-logs")
            try await render("clear-confirm")
            try await press("settings-cancel-clear-logs")
            try check(Diagnostics.supportSummary().contains("before_clear"), "Cancelling keeps diagnostic events")
            try await press("settings-clear-logs")
            try await press("settings-confirm-clear-logs")
            try await render("cleared")
            try check(UserDefaults(suiteName: suite)?.object(forKey: "diagnostics.v1") == nil &&
                      ModelUsage(defaults: defaults).day(at: now).total == 1200 && model.sideTasks.count == 6 &&
                      EdgeParking.restore(defaults).edge == .left, "Clearing logs preserves usage, tasks and docking")
            Diagnostics.record("after_clear")
            let summary = Diagnostics.supportSummary()
            try check(summary.contains("after_clear") && !summary.contains("before_clear"),
                      "The next diagnostic export starts with fresh events")
        }
        try await press("settings-advanced")
        try await Task.sleep(for: .milliseconds(250))
        checks += try await MotionCheck.tabTransitions(model: model, window: panel)
        defaults.set(Data(#"{"compactLayout":"horizontal"}"#.utf8), forKey: "modelSettings")
        let legacy = AppSettings.load(from: defaults)
        try check(legacy.capsuleMode == .floating && legacy.compactTaskLimit == 3, "Old preferences retain their original defaults")

        let url = URL(string: "http://127.0.0.1:19244/stream-finished/usage")!
        let result = try await ModelClient.request(url: url, key: "", body: ["model": "fixture", "stream": true,
            "stream_options": ["include_usage": true]], timeout: 3, onStream: { _,_ in })
        let meter = ModelUsage(defaults: defaults)
        meter.record(model: "gpt-6.2-sol", tier: "default", decisions: false, usage: result["usage"] as? [String: Any], at: now)
        meter.record(model: "gpt-6.2-sol", tier: "default", decisions: false,
                     usage: ["input_tokens": 200, "output_tokens": 0, "input_tokens_details": ["cached_tokens": 0]],
                     at: Calendar.current.date(byAdding: .day, value: -1, to: now)!)
        let summary = ModelUsage.Day.combined(ModelUsage(defaults: defaults).history(count: 7, ending: now))
        try check(summary.total == 2300 && summary.tokens.cache?.rate == 0.4 && summary.models["other"]?.cache == nil &&
                  summary.models["other"]?.estimate == nil && abs(summary.dollars - 0.00224) < 1e-9,
                  "Stream receipts survive reload, cache rates are weighted and unreported data stays unknown")
        for offset in 0..<30 {
            let date = Calendar.current.date(byAdding: .day, value: -offset, to: now)!
            let n = 26000 + (offset * 31213) % 97000
            ModelUsage.shared.record(model: "gpt-6.2-sol", tier: "default", decisions: false,
                usage: ["input_tokens": n, "output_tokens": n/3, "input_tokens_details": ["cached_tokens": n * (offset % 6) / 6]], at: date)
            ModelUsage.shared.record(model: "gpt-6-luna", tier: "default", decisions: false,
                usage: ["input_tokens": 123456 - n, "output_tokens": n/7], at: date)
        }
        panel.contentView = NSHostingView(rootView: SettingsView(model: model, initialTab: 1))
        try await Task.sleep(for: .milliseconds(240))
        try await press("settings-usage")
        try await render("tokens")
        try await segment("Cost")
        try await render("cost")
        try await press("usage-range-30")
        try await segment("Cache")
        panel.appearance = NSAppearance(named: .darkAqua)
        model.settings.appearance = .dark
        try await render("cache")
        try check(DebugHarness.accessibleElement("usage-total", in: panel.contentView!) != nil && !focus.tookFocus,
                  "Usage views and ranges render without desktop activation")
        try check(finished && !model.needsPermissionSetup && !model.routineAccess && saved.capsuleMode == .floating &&
                  saved.compactLayout == .horizontal && saved.compactTaskLimit == 4 && visible == 4,
                  "Changing mode, layout and task count persists without granting access")
        return checks
    }
}
#endif
