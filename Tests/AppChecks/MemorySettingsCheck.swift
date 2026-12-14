#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum MemorySettingsCheck {
    static func run() async throws -> [String] {
        let suite = "orvlet-memory-settings-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.settings.reduceMotion = true
        model.settings.appearance = .light
        let first = SideTask(kind: .workspace, title: "Weekly export")
        let other = SideTask(kind: .workspace, title: "Reading list")
        model.sideTasks = [first, other]
        let source = ChatMessage(taskID: first.id, text: "Export prices in Hong Kong dollars.", isUser: true)
        let second = ChatMessage(taskID: other.id, text: "Read my saved articles.", isUser: true)
        model.messages = [source, second]
        var ledger = TaskMemoryLedger()
        ledger.facts = [TaskMemoryFact(topic: "Currency", quote: source.text, kind: .constraint,
                                       sources: [source.id], updated: source.date)]
        var checks: [String] = []
        func require(_ value: Bool, _ label: String) throws {
            try StateMachineCheck.require(value, label, &checks)
        }
        try require(model.memoryDB.write(ledger, scope: "task", key: first.id.uuidString), "Settings fixture saved a task requirement")
        let preference = CardPresentationRule(subject: "Weather cards", instruction: "Show temperatures in Celsius.")
        try model.interfaceMemory.remember(preference)
        let site = "https://example.org/api/favorites"
        model.siteMemory.recordAPI(url: site, status: 403, taskID: other.id)
        guard let fact = model.taskMemoryItems.first, let entry = model.siteMemoryItems.first else {
            throw AppError.message("Settings fixture missing task memory or website experience")
        }
        let panel = NSPanel(contentRect: NSRect(x: -16000, y: -16000, width: 520, height: 710),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        defer { panel.orderOut(nil) }
        let focus = BackgroundFocusCheck()
        let view = NSHostingView(rootView: SettingsView(model: model, initialTab: 2))
        panel.contentView = view
        panel.orderBack(nil)
        func press(_ identifier: String) async throws {
            for _ in 0..<20 {
                view.layoutSubtreeIfNeeded()
                if let button = DebugHarness.accessibleElement(identifier, in: view),
                   button.responds(to: NSSelectorFromString("accessibilityFrame")),
                   let frame = (button.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue,
                   !frame.isEmpty {
                    let point = panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
                    guard view.bounds.contains(view.convert(point, from: nil)) else {
                        throw AppError.message("Settings control fell outside the viewport: " + identifier + " " + NSStringFromRect(frame))
                    }
                    let uptime = ProcessInfo.processInfo.systemUptime
                    func event(_ type: NSEvent.EventType) -> NSEvent {
                        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: uptime,
                            windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                            pressure: type == .leftMouseDown ? 1 : 0)!
                    }
                    // AppKit buttons can track synchronously inside mouseDown. Keep both events local to this panel.
                    NSApp.postEvent(event(.leftMouseUp), atStart: true)
                    panel.sendEvent(event(.leftMouseDown))
                    try await Task.sleep(for: .milliseconds(200))
                    return
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw AppError.message("Settings control missing: " + identifier)
        }
        model.taskOrder = [other.id, first.id]
        model.taskRanking.record(first.id, .open)
        model.learnedTaskOrder = [first.id, other.id]
        model.resetPersonalization()
        try require(model.taskRanking.habits.tasks.isEmpty && model.learnedTaskOrder.isEmpty &&
                    model.taskOrder == [other.id, first.id] && model.messages.count == 2,
                    "Reset clears learned ordering but preserves manual order and conversations")
        try await checkDisclosures(model, panel: panel, view: view, require: require)
        try require(DebugHarness.accessibleElement("reveal-agent-files", in:view) != nil &&
                    DebugHarness.accessibleElement("clear-agent-memory", in:view) == nil, "File access is visible and destructive actions are tucked away")
        try await SideScreenCheck.snapshot(panel, path:"/tmp/orvlet-agent-data.png")
        try await press("manage-agent-memory")
        try await press("reset-app")
        try require(DebugHarness.accessibleElement("confirm-agent-reset", in:view) != nil,
                    "Reset App opens a confirmation before restoring deleted built-ins")
        try await SideScreenCheck.snapshot(panel,path:"/tmp/orvlet-reset-app.png")
        try await press("cancel-agent-reset")
        try await press("manage-agent-memory")
        try await press("clear-agent-memory")
        try require(DebugHarness.accessibleElement("reveal-agent-files", in:view) == nil &&
                    DebugHarness.accessibleElement("confirm-agent-reset", in:view) != nil, "Settings separates irreversible memory reset from revealing retained files")
        try await SideScreenCheck.snapshot(panel, path:"/tmp/orvlet-agent-reset.png")
        model.settings.appearance = .dark
        try await Task.sleep(for:.milliseconds(140))
        try await SideScreenCheck.snapshot(panel, path:"/tmp/orvlet-agent-reset-dark.png")
        model.settings.appearance = .light
        try await press("cancel-agent-reset")
        try await press("review-saved-memory")
        try require(DebugHarness.accessibleElement("forget-" + entry.id, in: view) != nil,
                    "Settings displays a separate control for the website observation")
        for appearance in [AppAppearance.light, .dark] {
            model.settings.appearance = appearance
            try await Task.sleep(for: .milliseconds(100))
            view.layoutSubtreeIfNeeded()
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-saved-memory-" + appearance.rawValue + ".png")
        }
        try await press("forget-card/" + preference.subject)
        try require(model.interfaceMemory.cardRules == [preference], "Card preferences remain active until confirmed")
        try await press("confirm-forget-card/" + preference.subject)
        try require(InterfaceMemory(defaults: defaults).cardRules.isEmpty && model.taskMemoryItems.count == 1
                    && model.siteMemoryItems.count == 1, "Forgetting a card preference persists independently of task and site memory")
        try await press("forget-" + fact.id)
        try require(model.taskMemoryItems.count == 1, "Selecting Forget leaves the fact available until confirmation")
        try await press("confirm-forget-" + fact.id)
        try require(model.taskMemoryItems.isEmpty && model.siteMemoryItems.count == 1,
                    "Confirming Forget removes the selected fact and preserves the site observation")
        panel.orderOut(nil)
        try require(!focus.tookFocus, "Reviewing and forgetting memory in the offscreen settings preserves desktop focus")

        _ = model.memoryDB.write(ledger, scope: "task", key: first.id.uuidString)
        model.siteMemory.recordAPI(url: "https://reading.example/api/favorites", status: 401, taskID: first.id)
        try require(model.clearChatMessages(taskID: first.id) && model.taskMemoryItems.isEmpty
                    && model.siteMemoryItems.map(\.id) == [entry.id] && model.messages.map(\.id) == [second.id],
                    "Clearing one task removes its facts and site contributions, preserving another conversation")
        let clearedPages = await model.clearLocalData(.pages)
        try require(clearedPages && model.siteMemoryItems.isEmpty && model.messages.map(\.id) == [second.id],
                    "Clearing recent pages forgets site observations and retains conversation text")
        defaults.set(try JSONEncoder().encode([source, second]), forKey: "conversation.v1")
        defaults.set([first.id.uuidString: true], forKey: "pendingConversationClear.v1")
        let reopened = AppModel(defaults: defaults)
        try require(reopened.messages.map(\.id) == [second.id] && defaults.object(forKey: "pendingConversationClear.v1") == nil,
                    "Restart completes an interrupted task clear before the next conversation")
        defaults.set(try JSONEncoder().encode([source, second]), forKey: "conversation.v1")
        defaults.set([first.id.uuidString: false], forKey: "pendingConversationClear.v1")
        let memoryOnly = AppModel(defaults: defaults)
        try require(memoryOnly.messages.map(\.id) == [source.id, second.id] && !memoryOnly.hasPendingMemoryClear(first.id),
                    "Retrying a pending memory deletion preserves later messages")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:root) }
        let reset = AgentMemoryReset(root:root,defaults:defaults,domain:suite)
        let folder = root.appendingPathComponent("Attachments")
        let docs = root.appendingPathComponent("Documents")
        let dbURL = root.appendingPathComponent("Memory/memory-v1.sqlite")
        let ext = root.appendingPathComponent("Chromium")
        let data = Data([1,8,0,3])
        for dir in [folder,docs,ext] { try fm.createDirectory(at:dir,withIntermediateDirectories:false) }
        try data.write(to:docs.appendingPathComponent("original.bin"))
        try data.write(to:ext.appendingPathComponent("extension.fixture"))
        let a = LocalAttachment(id:UUID(),name:"input.bin",isImage:false,textHandle:nil)
        try data.write(to:folder.appendingPathComponent(a.id.uuidString+".bin"))
        try JSONEncoder().encode([first.id:[a]]).write(to:folder.appendingPathComponent("index.json"))
        try require(MemoryDatabase(url:dbURL).write(ledger,scope:"task",key:first.id.uuidString),"Seed independent on-disk recall storage")
        defaults.set("untouched",forKey:"modelSettings")
        defaults.set(data,forKey:"work.recovery.unreadable.sample")
        defaults.set(try JSONEncoder().encode([first]),forKey:"taskHistory.v1")
        defaults.set(try JSONEncoder().encode([first]),forKey:"sideTasks.v1")
        defaults.set(try JSONSerialization.data(withJSONObject:["artifacts":[first.id.uuidString,["title":"Retain result","values":["output":"42"]]],"goals":["private goal"]]),forKey:"work.v1")
        try reset.request()
        let lock = try reset.acquire(exclusive:false,wait:false)
        let writerLock = try? reset.acquire(exclusive:true,wait:false)
        close(lock)
        if let writerLock { close(writerLock) }
        try require(writerLock == nil,"A live profile prevents destructive cleanup")
        try data.write(to:reset.retainedFiles)
        let rejected = (try? reset.finish()) == nil
        try require(rejected && reset.pending && fm.fileExists(atPath:docs.path),"Failed retention never reports success or discards the only document")
        try fm.removeItem(at:reset.retainedFiles)
        let token = try reset.enter()
        close(token)
        try reset.finish()
        let reopenedClean = AppModel(defaults:defaults,memoryURL:dbURL)
        reopenedClean.loadSideTasks()
        try require(!reset.pending && reopenedClean.messages.isEmpty && reopenedClean.sideTasks.isEmpty &&
                    reopenedClean.routingContext(explicit:nil).isEmpty && reopenedClean.taskMemoryItems.isEmpty &&
                    reopenedClean.interfaceMemory.recipes.map(\.id) == BundledMethods.recipes.map(\.id) &&
                    defaults.object(forKey:"work.recovery.unreadable.sample") == nil,
                    "Restart sees no prior routing targets, recoverable work, learned designs or facts, and preserves bundled presets")
        let archived = try fm.contentsOfDirectory(at:reset.retainedFiles,includingPropertiesForKeys:nil)[0]
        let shown = try reset.userContent(reopenedClean)
        let retained = shown.appendingPathComponent("Retained Files")
        try require(try Data(contentsOf:retained.appendingPathComponent("original.bin")) == data &&
            Data(contentsOf:retained.appendingPathComponent("input.bin")) == data &&
            !fm.fileExists(atPath:retained.appendingPathComponent("index.json").path),
            "Opening the user folder after a reset keeps document and attachment bytes accessible without internal manifests")
        let original = try Data(contentsOf:archived.appendingPathComponent("Documents/original.bin"))
        let attachment = try Data(contentsOf:archived.appendingPathComponent("Attachments/Files/input.bin"))
        let savedDefinition = try String(contentsOf:archived.appendingPathComponent("Cards/work.v1.json"),encoding:.utf8)
        let extensionData = try Data(contentsOf:ext.appendingPathComponent("extension.fixture"))
        try require(original == data && attachment == data && savedDefinition.contains("Retain result") &&
                    !savedDefinition.contains("private goal") && reset.finderLocations.map(\.path) == [reset.retainedFiles.path] &&
                    extensionData == data && defaults.string(forKey:"modelSettings") == "untouched",
                    "Finder retains named files and generated results byte-for-byte, outside the active profile, with settings and Chromium untouched")
        return checks
    }

    private static func checkDisclosures(_ model: AppModel, panel: NSPanel, view: NSView,
                                         require: (Bool, String) throws -> Void) async throws {
        let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        func toggle(_ id: String, wait: Int) async throws {
            guard let button = DebugHarness.accessibleElement(id, in: view), button.responds(to: action) else {
                throw AppError.message("Missing settings control " + id)
            }
            _ = button.perform(action)
            try await Task.sleep(for: .milliseconds(wait))
            view.layoutSubtreeIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(120))
        try await toggle("settings-tab-0", wait: 140)
        let reduceMotion = model.settings.reduceMotion
        defer { model.settings.reduceMotion = reduceMotion }
        model.settings.reduceMotion = false
        try await Task.sleep(for: .milliseconds(80))
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-inline-closed.png")
        let originalFrame = panel.frame
        for page in ["advanced", "sounds", "browser"] {
            try await toggle("settings-" + page, wait: 95)
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-opening-" + page + ".png")
            try await Task.sleep(for: .milliseconds(625))
            try require(panel.frame == originalFrame &&
                DebugHarness.accessibleElement("settings-back", in: view) == nil &&
                ["sounds", "browser", "advanced"].allSatisfy {
                    DebugHarness.accessibleElement("settings-" + $0, in: view) != nil
                }, page + " unfolds inline without leaving General")
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-inline-" + page + ".png")
            if page == "advanced" {
                guard let button = DebugHarness.accessibleElement("settings-copy-diagnostics", in: view),
                      let rect = (button.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue else {
                    throw AppError.message("Missing bottom control in Advanced")
                }
                try require(panel.frame.contains(rect), "Advanced reveals its last control without manual scrolling")
            }
            try await toggle("settings-" + page, wait: 440)
            try require(DebugHarness.accessibleElement("command-suggestion-rows", in: view) == nil &&
                DebugHarness.accessibleElement("preview-persistent", in: view) == nil,
                page + " closes from the same row")
        }
        try await toggle("settings-sounds", wait: 60)
        try await toggle("settings-sounds", wait: 60)
        try await toggle("settings-sounds", wait: 420)
        try await toggle("settings-advanced", wait: 720)
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-inline-combined.png")
        try require(DebugHarness.accessibleElement("preview-persistent", in: view) != nil &&
                   DebugHarness.accessibleElement("command-suggestion-rows", in: view) != nil,
                   "Quick reversals settle on the last tap and sections stay open independently")
        model.settings.reduceMotion = true
        try await toggle("settings-advanced", wait: 110)
        try await toggle("settings-sounds", wait: 110)
        try require(DebugHarness.accessibleElement("command-suggestion-rows", in: view) == nil &&
                   DebugHarness.accessibleElement("preview-persistent", in: view) == nil,
                   "Reduced motion collapses the sections immediately")
        try await toggle("settings-tab-2", wait: 160)
    }

}

extension DebugHarness {
    static func accessibleElement(_ identifier: String, in node: NSObject, depth: Int = 0) -> NSObject? {
        guard depth < 32 else { return nil }
        if node.responds(to: NSSelectorFromString("accessibilityIdentifier")),
           node.value(forKey: "accessibilityIdentifier") as? String == identifier { return node }
        guard node.responds(to: NSSelectorFromString("accessibilityChildren")),
              let children = node.value(forKey: "accessibilityChildren") as? [NSObject] else { return nil }
        for child in children {
            if let result = accessibleElement(identifier, in: child, depth: depth + 1) { return result }
        }
        return nil
    }
}
#endif
