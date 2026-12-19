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
        var finished = false
        panel.contentView = NSHostingView(rootView: DailyPermissionSetup(model: model) { finished = true })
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
        let visible = model.ambientTasks.count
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
