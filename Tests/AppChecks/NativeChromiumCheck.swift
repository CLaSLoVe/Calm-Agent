#if DEBUG
import AppKit
import SwiftUI

/// Give the renderer a local key-window state without asking WindowServer to
/// change keyboard focus, activate the app, or disturb the user's active app.
private final class NativeInputCheckPanel: NSPanel {
    var simulatedKey = false
    override var isKeyWindow: Bool { simulatedKey }
}

/// Real native Chromium, isolated profile, nonactivating windows outside every screen.
@MainActor
enum NativeChromiumCheck {
    static func start() async {
        setbuf(stdout, nil)
        var checks: [String] = []
        let suite = "orvlet-native-check-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.autoAdapt = false
        model.settings.reduceMotion = true
        var activated = false
        let observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                if (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier == ProcessInfo.processInfo.processIdentifier { activated = true }
            }
        }
        defer { NSWorkspace.shared.notificationCenter.removeObserver(observer); defaults.removePersistentDomain(forName: suite) }
        var second: BrowserController?
        var panel: NSPanel?
        func require(_ condition: Bool, _ label: String) throws { try StateMachineCheck.require(condition, label, &checks) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }
        let grouped = CommandLine.arguments.contains("--verify-grouped-playback")
        let extensionOnly = CommandLine.arguments.contains("--verify-adguard-only")
        let liveVideo = CommandLine.arguments.contains("--verify-live-video") || extensionOnly
        let report = URL(fileURLWithPath: grouped ? "/tmp/orvlet-native-grouped.json" : extensionOnly ? "/tmp/orvlet-native-adguard.json" : liveVideo ? "/tmp/orvlet-native-video-checks.json" : "/tmp/orvlet-native-browser-checks.json")
        do {
            try require(NativeChromium.available && model.usesNativeBrowser, "Built-in uses the compiled native Chromium backend")
            try require(NSApp.windows.allSatisfy { !$0.isVisible }, "Native checks start without showing a window")
            if liveVideo || grouped {
                if !grouped, let source = ProcessInfo.processInfo.environment["ORVLET_TEST_ADGUARD_DIR"] {
                    try model.nativeExtensions.prepare(URL(fileURLWithPath: source))
                    try model.nativeExtensions.install()
                    let browser = model.browser
                    let fixture = "http://127.0.0.1:19244/fixture"
                    let probe = """
                        (async () => {
                            if (location.href !== '\(fixture)' || !(await fetch('/fixture')).ok) return null;
                            try { await fetch('/pl/_ajax/ablck.php'); return false; }
                            catch { return true; }
                        })()
                        """
                    let blocked: Bool = try await browser.navigateReading(to: fixture, script: probe) { $0 as? Bool }
                    try require(blocked, "AdGuard blocks the filtering fixture while ordinary requests succeed")
                }
                if grouped {
                    let browser = model.browser
                    let ready: Bool = try await browser.navigateReading(to: "http://127.0.0.1:19244/fixture", script:
                        "(() => { const a=document.querySelector('audio'); if(!a) return null; a.volume=0; a.muted=true; return true })()") { $0 as? Bool }
                    try require(ready, "A silent local recording is loaded")
                    let current = SideTask(id: browser.id, kind: .web, title: "Recording A", plan: BuiltinCards.music(observation: ["hasMedia": true]), hidden: true, hasMedia: true, listening: true)
                    let saved = SideTask(kind: .web, title: "Recording B", plan: BuiltinCards.music(observation: ["hasMedia": true]), hidden: true, hasMedia: true, listening: true)
                    model.sideTasks = [current, saved]
                    let ids = model.sideTasks.map { model.work.syncNative($0, goalID: nil) }
                    let group = WorkView(id: UUID(), artifacts: ids, selected: ids[0], layout: .select, title: "Recordings")
                    try model.work.putView(group)
                    try model.projectWorkView(group.id)
                    let value = JSONText.encode(["workSelection": ids[0].uuidString])
                    // The fixture stays silent. Delay only its first play(), beyond the bridge acknowledgement window.
                    _ = try await browser.evaluate("""
                        (() => {
                          const a = document.querySelector('audio'), start = a.play.bind(a);
                          window.playCalls = 0;
                          a.play = () => ++window.playCalls === 1
                            ? new Promise((resolve,reject) => setTimeout(() => start().then(resolve,reject), 7100))
                            : start();
                          return true;
                        })()
                        """)
                    model.cardAction(group.id, action: "playback", value: value)
                    await model.musicJobs[current.id]?.value
                    let playing = try await browser.observe()
                    try require(playing["playing"] as? Bool == true && model.musicErrors[current.id] == nil &&
                                (playing["currentTime"] as? Double ?? 0) > 0, "Grouped Play advances the selected recording")
                    try require(try await browser.evaluate("window.playCalls") as? Int == 1,
                                "Delayed playback is observed on the same player without pressing Play twice")
                    model.cardAction(group.id, action: "playback", value: value)
                    await model.musicJobs[current.id]?.value
                    try require(model.taskEvents.contains { $0.task == group.id && $0.event == "pause requested" },
                                "The bound grouped control routes a pause after the player refresh")
                    try require((try await browser.observe())["playing"] as? Bool == false, "Grouped Pause stops that recording")
                    // Explicit Play may clear mute. Check both transitions from the observed paused state.
                    guard let initialMute = (try await browser.observe())["muted"] as? Bool else {
                        throw AppError.message("The paused player has no mute state")
                    }
                    for muted in [!initialMute, initialMute] {
                        model.cardAction(group.id, action: "sound", value: value)
                        await model.musicJobs[current.id]?.value
                        try require((try await browser.observe())["muted"] as? Bool == muted && model.musicErrors[current.id] == nil,
                                    "Grouped sound toggles the selected recording and verifies the result")
                    }
                    try require(model.recoverPlayback(group.id), "The grouped player accepts recovery")
                    await model.musicJobs[current.id]?.value
                    try require((try await browser.observe())["playing"] as? Bool == true && model.musicErrors[current.id] == nil &&
                                model.sideTasks.count == 3, "Recovery resumes the same recording without adding a card")
                } else if extensionOnly {
                    try require(ProcessInfo.processInfo.environment["ORVLET_TEST_ADGUARD_DIR"] != nil, "Installed extension fixture supplied")
                } else if ProcessInfo.processInfo.environment["ORVLET_TEST_YOUTUBE_QUEUE"] == "1" {
                    checks += try await checkLiveYouTubeQueue(model)
                } else {
                    checks += try await checkLiveRecording(model, youtube: false)
                    checks += try await checkLiveRecording(model, youtube: true)
                }
                model.browser.dispose()
                await model.nativeBrowserHost.shutdown()
                try require(!activated, "Live video checks complete without activating Orvlet")
                NativeChromium.stopApplication {
                    try? JSONSerialization.data(withJSONObject: ["ok": !NativeChromium.running, "checks": checks]).write(to: report)
                    exit(NativeChromium.running ? 1 : 0)
                }
                return
            }
            model.settings.allowAgents = false
            model.settings.restoreLastSession = true
            let emptyNative = model.browser
            try model.prepareBrowserForNewTask()
            try require(model.browser === emptyNative, "Preparing an empty native Chromium page keeps its browser identity")
            model.settings.browserEngine = .systemBrowser
            try model.prepareBrowserForNewTask()
            try require(model.browser.systemPage?.host === model.systemBrowserHost,
                "Selecting Default browser gives the next empty page the default browser host")
            model.settings.browserEngine = .builtIn
            try model.prepareBrowserForNewTask()
            try require(model.browser.systemPage?.host === model.nativeBrowserHost,
                "Returning to Built-in gives the next empty page the native Chromium host")
            let autoplay = CommandLine.arguments.contains("--verify-native-disabled")
            model.settings.resumePlaybackOnLaunch = autoplay
            let saved = SavedSession(url: "http://127.0.0.1:19244/fixture?native=one", title: "Saved recording",
                                     volume: 0.37, listening: true, wasPlaying: true, taskID: model.browser.id)
            let recordingOwner = SideTask(id: model.browser.id, kind: .web, title: saved.title,
                                          sourceURL: saved.url, hasMedia: true, listening: true)
            _ = model.work.syncNative(recordingOwner, goalID: nil)
            model.work.save()
            model.sessions.put(saved)
            let resumeRequestDate = Date()
            model.start()
            let id: UUID
            if autoplay {
                try require(model.restoringSession, "Explicit resume-on-launch starts restoring the playing session")
                await model.restoreTask?.value
                id = model.browser.id
            } else {
                guard let restoredID = model.selectedTaskID else { throw AppError.message("Missing saved card") }
                id = restoredID
                guard let idlePage = model.browser.systemPage else { throw AppError.message("Missing native page") }
                let hiddenSource = NSHostingView(rootView: BrowserPageSurface(page: idlePage, visible: false))
                let idlePanel = NSPanel(contentRect: NSRect(x: -20000, y: -20000, width: 200, height: 80),
                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                idlePanel.contentView = hiddenSource
                idlePanel.orderBack(nil)
                hiddenSource.layoutSubtreeIfNeeded()
                try await settle()
                idlePanel.orderOut(nil)
                try require(!NativeChromium.running && idlePage.nativeBrowser == nil &&
                    model.quickMediaTasks.contains { $0.id == id && !$0.playing },
                    "Launching with saved playback restores its controls while the hidden source and Keychain stay idle")
                if CommandLine.arguments.contains("--verify-native-persistence") {
                    model.controlMedia(id, operation: "toggle")
                    let deadline = Date().addingTimeInterval(30)
                    while model.sideTasks.first(where: { $0.id == id })?.playing != true && Date() < deadline {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    try require(model.browser.id == id && model.sideTasks.first(where: { $0.id == id })?.playing == true,
                        "Play on a dormant capsule starts the original task and keeps it available for saving progress")
                    try await model.performMusicControl(id, operation: "pause")
                } else {
                    try await model.prepareTaskSource(id)
                }
            }
            let browser = model.browser
            guard let page = browser.systemPage else { throw AppError.message("Missing restored native page") }
            try require(browser.id == id && NativeChromium.running && NSApp.delegate is AppDelegate,
                "Opening the saved task starts the selected browsing session and preserves its identity and app delegate")
            try require(try await page.evaluate("document.querySelector('audio').paused") as? Bool == !autoplay,
                "Restored playback follows the user's resume-on-launch preference")
            try require(try await page.evaluate("Math.abs(document.querySelector('audio').volume - 0.37) < 0.01") as? Bool == true,
                "Restoration preserves the saved media volume")
            guard let native = page.nativeBrowser else { throw AppError.message("Missing native Chromium view") }
            guard let parking = native.view.window else { throw AppError.message("Missing native parking window") }
            try require(!parking.isVisible, "A background page keeps its parking window ordered out")
            try require(!native.view.subviews.isEmpty, "A real Chromium child view is embedded in the app process")
            try require(try await page.evaluate("navigator.userAgent.includes('Chrome/')") as? Bool == true, "The built-in page runs Chromium")
            try require(model.nativeBrowserHost.root.path.contains("orvlet-native-"), "Native checks use an isolated profile")
            try model.prepareBrowserForNewTask(destination: saved.url)
            try require(model.browser === browser && browser.systemPage?.nativeBrowser === native,
                "Reopening the same native URL reuses its live player and browser slot")
            let restarted = CommandLine.arguments.contains("--verify-native-persistence")
            let disabled = CommandLine.arguments.contains("--verify-native-disabled")
            let retained = CommandLine.arguments.contains("--verify-saved-logins")
            let store = model.nativeExtensions
            try require(store.keepLogins == disabled, "Website login persistence requires explicit opt-in")
            for expression in ["document.cookie.includes('orvlet_native=retained')", "document.cookie.includes('orvlet_session=retained')", "localStorage.orvlet_native==='retained'"] {
                try require(try await page.evaluate(expression) as? Bool == retained, "Site storage follows the selected session mode")
            }
            _ = try await page.evaluate("document.cookie='orvlet_native=retained; Max-Age=86400; Path=/';document.cookie='orvlet_session=retained; Path=/';localStorage.orvlet_native='retained';true")
            try await settle()
            if !disabled {
                try require(!FileManager.default.fileExists(atPath: store.root.appendingPathComponent("Default").path),
                    "Guest browsing leaves the saved Chromium profile untouched")
            }
            checks += try await SiteMemoryCheck.run(browserOnly: true)
            let shouldFilter = restarted && !disabled
            try require(try await page.evaluate("document.documentElement.dataset.nativeExtension==='installed'") as? Bool == shouldFilter,
                "Only installed and enabled extensions run content scripts")
            try require(try await page.evaluate("(async()=>{try{await fetch('/pl/_ajax/ablck.php');return false}catch{return true}})()") as? Bool == shouldFilter,
                "User-installed network rules apply only while enabled")
            if !restarted {
                checks += try await checkPendingPlayback(model)
                checks += try await checkSinglePlayer(model)
                checks += try await checkYouTubeAdSkipping(model)
                try require(store.entries.isEmpty, "Fresh profiles contain no preinstalled extensions")
                let oldProfile = store.root.appendingPathComponent("MigrationFixture")
                try FileManager.default.createDirectory(at: oldProfile, withIntermediateDirectories: false)
                let imported = NativeExtensions.Entry(id: "user-extension", name: "User choice", version: "1", enabled: false, digest: "local")
                let bundled = NativeExtensions.Entry(id: "old-package", name: "Previous default", version: "1", enabled: true, digest: "bundled")
                try JSONEncoder().encode([imported, bundled]).write(to: oldProfile.appendingPathComponent("extensions.json"))
                try NativeExtensions.removeBundledRegistrations(in: oldProfile)
                try require(NativeExtensions(root: oldProfile).entries == [imported],
                    "Upgrade preserves the user's installed extensions and drops automatic registrations")
                let source = model.nativeBrowserHost.root.appendingPathComponent("ImportFixture")
                try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
                let manifest: [String: Any] = ["manifest_version": 3, "name": "Local filtering check", "version": "1.0",
                    "permissions": ["storage", "declarativeNetRequest"], "host_permissions": ["http://127.0.0.1/*"],
                    "options_page": "options.html",
                    "declarative_net_request": ["rule_resources": [["id": "local_rules", "enabled": true, "path": "rules.json"]]],
                    "content_scripts": [["matches": ["http://127.0.0.1/*"], "js": ["content.js"], "run_at": "document_end"]]]
                try JSONSerialization.data(withJSONObject: manifest).write(to: source.appendingPathComponent("manifest.json"))
                try Data(#"[{"id":1,"priority":1,"action":{"type":"block"},"condition":{"urlFilter":"/pl/_ajax/ablck.php","resourceTypes":["xmlhttprequest"]}}]"#.utf8).write(to: source.appendingPathComponent("rules.json"))
                try Data("<title>Extension settings fixture</title>".utf8).write(to: source.appendingPathComponent("options.html"))
                try Data("document.documentElement.dataset.nativeExtension='installed';".utf8).write(to: source.appendingPathComponent("content.js"))
                try store.prepare(source)
                try require(store.pending?.permissions.contains("storage") == true && store.entries.isEmpty,
                    "Import shows requested permissions before installation")
                try store.install()
                try require(store.entries.count == 1 && store.pending == nil && store.restartRequired,
                    "Installation persists the reviewed package")
                var rejected = false
                do { try store.prepare(source) } catch { rejected = true }
                try require(rejected, "An identical extension package cannot be installed twice")
                try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("linked.js"), withDestinationURL: source.appendingPathComponent("content.js"))
                rejected = false
                do { _ = try NativeExtensions.fingerprint(source) } catch { rejected = true }
                try require(rejected, "Extension import rejects symbolic links before copying")
            }
            if disabled {
                try require(store.entries.count == 1 && store.entries.first?.enabled == false, "Disabled state survives restart")
                if retained, let entry = store.entries.first {
                    try store.remove(entry.id)
                    try require(store.entries.isEmpty, "Users can remove an installed extension")
                }
                browser.dispose()
                await model.nativeBrowserHost.shutdown()
                NativeChromium.stopApplication {
                    try? JSONSerialization.data(withJSONObject: ["ok": !NativeChromium.running && !activated, "checks": checks]).write(to: report)
                    exit(NativeChromium.running || activated ? 1 : 0)
                }
                return
            }
            _ = try await page.evaluate("document.querySelector('audio').muted=true;true")
            if !restarted {
                try await requestedPlay(model, id: id, receivedAt: resumeRequestDate)
                try require(!browser.userPausedPlayback && model.playbackCoordinator.owner == id,
                    "A chat Play request releases the hold installed while restoring its saved player")
            } else {
                browser.setUserPlaybackPaused(false, origin: "native_check")
                await browser.applyPlaybackPolicy()
                _ = try await browser.action(["action": "media", "operation": "play"])
            }
            let playing = try await browser.observe()
            try require(playing["playing"] as? Bool == true, "Muted local playback works while the native view is parked in the background")
            if !restarted {
                checks += try await checkReminderAudio(model, page: page, owner: id)
            }
            browser.setUserPlaybackPaused(true, origin: "native_check")
            await browser.applyPlaybackPolicy()
            try require(try await page.evaluate("document.querySelector('audio').paused") as? Bool == true, "Native playback respects the shared pause state")
            if !restarted {
                var superseded = false
                do { try await requestedPlay(model, id: id, receivedAt: resumeRequestDate) }
                catch is CancellationError { superseded = true }
                let paused = try await page.evaluate("document.querySelector('audio').paused") as? Bool
                try require(superseded && paused == true && browser.userPausedPlayback,
                    "An earlier chat Play cannot undo a newer manual pause")
                browser.updateState(try await browser.observe())
                let originalTasks = Set(model.sideTasks.map(\.id))
                model.selectChat(true)
                model.predictionEngine.predictionFixture = PredictionCheck.recorded
                model.command = "播放"
                guard let choice = model.commandSuggestions.first, choice.hasPrefix("播放「") else {
                    throw AppError.message("The restored paused recording was not offered for 播放")
                }
                model.acceptCommandSuggestion(choice, submit: true)
                var resumed = false
                for _ in 0..<50 {
                    if try await page.evaluate("!document.querySelector('audio').paused") as? Bool == true {
                        resumed = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                try require(resumed && model.browser === browser && model.playbackCoordinator.owner == id
                    && originalTasks == Set(model.sideTasks.map(\.id)),
                    "Accepting 播放 resumes the original recording without creating a second task")
                browser.setUserPlaybackPaused(true, origin: "native_check")
                await browser.applyPlaybackPolicy()
            }
            _ = try await page.evaluate("""
                document.body.innerHTML='<main style="padding:32px;font:18px system-ui;background:#faf9fe;color:#282631;height:1400px"><h1>Native Chromium</h1><input id="checkInput" aria-label="Message" style="width:240px;height:32px"><button id="checkButton" style="margin:16px;height:36px">Run</button><p id="result">Ready</p></main>';
                document.getElementById('checkButton').onclick=e=>{document.getElementById('result').textContent='Clicked';window.realClick=e.isTrusted};true
                """)
            if !restarted {
                let observed = try await browser.observe()
                let action = BoundCardAction(id: "runCard", binding: PageBinding(action: "click", role: "button", name: "Run"), compactLabel: "Run")
                let plan = try SurfacePlan(components: [], width: 300, height: 130,
                    markup: CardMarkup(html: "<button data-action='runCard'>Run</button>", css: ""), actions: [action]).validated(observation: observed)
                guard let selected = plan.actions?.first, let boundPage = selected.compactPageURL else {
                    throw AppError.message("Missing the observed page identity on a generated capsule action")
                }
                var arguments = selected.binding.dictionary
                arguments["expectedPage"] = boundPage + "#other"
                var rejected = false
                do { _ = try await browser.action(arguments) } catch { rejected = true }
                let untouched = try await page.evaluate("document.getElementById('result').textContent==='Ready'") as? Bool
                try require(rejected && untouched == true, "A generated capsule cannot apply its click to a different page")
                arguments["expectedPage"] = boundPage
                _ = try await browser.action(arguments)
                try require(try await page.evaluate("document.getElementById('result').textContent==='Clicked'") as? Bool == true,
                            "The generated web capsule runs its registered click on the observed page")
            }
            let window = NativeInputCheckPanel(contentRect: NSRect(x: -16000, y: -16000, width: 640, height: 420),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel = window
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            let viewport = NativeChromiumViewport(page: page, browser: native)
            viewport.frame = NSRect(x: 0, y: 0, width: 640, height: 420)
            viewport.presented = true
            let content = NSView(frame: viewport.frame)
            content.addSubview(viewport)
            viewport.autoresizingMask = [.width, .height]
            window.contentView = content
            window.orderBack(nil)
            viewport.layoutSubtreeIfNeeded()
            try await settle()
            try require(native.view.window === window, "Opening the page reparents the same live native view into Orvlet")
            try require(page.frame == nil, "Native presentation does not start a JPEG screencast")
            let restoredSize = viewport.frame.size
            let stationaryFrame = window.frame
            var aligned = true
            for step in 0..<40 {
                let inset: CGFloat = step.isMultiple(of: 2) ? 1.5 : 0
                viewport.setFrameSize(NSSize(width: restoredSize.width - inset, height: restoredSize.height - inset))
                viewport.needsLayout = true
                viewport.layoutSubtreeIfNeeded()
                let drawn = native.view.convert(native.view.bounds, to: viewport)
                let expected = NSRect(origin: viewport.bounds.origin, size: NSSize(
                    width: ceil(viewport.bounds.width), height: ceil(viewport.bounds.height)))
                if drawn != expected || native.view.bounds.size != expected.size { aligned = false }
            }
            try require(aligned && viewport.frame.size == restoredSize && window.frame == stationaryFrame,
                        "Half-point layout changes keep the browser aligned to the top left and covering the viewport in whole points")
            let point = try await page.evaluate("(()=>{const r=document.getElementById('checkButton').getBoundingClientRect();return {x:r.x+r.width/2,y:r.y+r.height/2}})()") as! [String: Double]
            let local = NSPoint(x: point["x"]!, y: point["y"]!)
            let inWindow = viewport.convert(local, to: nil)
            guard let hit = window.contentView?.hitTest(window.contentView!.convert(inWindow, from: nil)) else { throw AppError.message("Native hit testing found no content") }
            let began = ContinuousClock.now
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { hit.mouseDown(with: event) } else { hit.mouseUp(with: event) }
            }
            var clicked = false
            for _ in 0..<100 {
                if try await page.evaluate("window.realClick===true && document.getElementById('result').textContent==='Clicked'") as? Bool == true { clicked = true; break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try require(clicked, "Native Cocoa mouse events click the correct element without CDP input forwarding")
            print("Native input observed through CDP after: \(began.duration(to: .now))")
            _ = window.makeFirstResponder(nil)
            window.simulatedKey = true
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            native.focusRenderer()
            _ = try await page.evaluate("document.getElementById('checkInput').focus();true")
            try await settle()
            guard let input = hit as? NSTextInputClient else { throw AppError.message("Chromium content does not implement native text input") }
            input.insertText("你好 Orvlet", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await settle()
            print("Native text diagnostics: \(type(of:hit)), first responder \(window.firstResponder === hit), key \(window.isKeyWindow), \(try await page.evaluate("({value:document.getElementById('checkInput').value,active:document.activeElement?.id,focus:document.hasFocus()})") ?? "nil")")
            try require(try await page.evaluate("document.getElementById('checkInput').value") as? String == "你好 Orvlet",
                "The Chromium native text client accepts Unicode without a remote input queue")
            input.setMarkedText("输入", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            input.insertText("输入", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await settle()
            try require(try await page.evaluate("document.getElementById('checkInput').value.endsWith('输入')") as? Bool == true, "Native IME composition commits inside Chromium")
            let screenshot = try await browser.screenshot()
            try Data(base64Encoded: screenshot)!.write(to: URL(fileURLWithPath: "/tmp/orvlet-native-page.png"))
            if let bitmap = viewport.bitmapImageRepForCachingDisplay(in: viewport.bounds) {
                viewport.cacheDisplay(in: viewport.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/orvlet-native-view.png"))
            }
            let initialFrame = window.frame
            for _ in 0..<5 {
                viewport.presented = false; viewport.needsLayout = true; viewport.layoutSubtreeIfNeeded()
                try require(native.view.window === parking && !parking.isVisible,
                    "Returning to the card parks the page without showing a separate window")
                viewport.presented = true; viewport.needsLayout = true; viewport.layoutSubtreeIfNeeded()
            }
            try require(window.frame == initialFrame && native.view.window === window, "Repeated page/card switches preserve the outer window size")
            try require(try await page.evaluate("document.getElementById('checkInput').value") as? String == "你好 Orvlet输入", "Page state survives repeated native-view reparenting")
            for size in [NSSize(width: 420, height: 300), NSSize(width: 780, height: 510), NSSize(width: 640, height: 420)] {
                window.setContentSize(size); viewport.needsLayout = true; viewport.layoutSubtreeIfNeeded()
            }
            try await settle()
            try require(abs((try await page.evaluate("innerWidth") as? Double ?? 0) - viewport.bounds.width) <= 1,
                "Native compositor dimensions match the visible viewport after resizing")
            // A recent trusted click grants a short-lived activation token.
            // Wait for it to expire before testing an unsolicited popup.
            for _ in 0..<40 {
                if try await page.evaluate("navigator.userActivation.isActive") as? Bool != true { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            _ = try await page.evaluate("window.open('/fixture?popup=blocked');alert('background dialog');true")
            try await settle()
            try require(try await page.evaluate("location.search.includes('native=one')") as? Bool == true, "Automatic popups and dialogs cannot open desktop windows or replace the task")
            let other = BrowserController(model: model)
            second = other
            other.setUserPlaybackPaused(true, origin: "native_check")
            _ = try await other.action(["action": "navigate", "url": "http://127.0.0.1:19244/fixture?native=two"])
            try require(try await other.evaluate("document.cookie.includes('orvlet_native=retained') && typeof window.realClick==='undefined'") as? Bool == true,
                "Independent native pages share login state without sharing their DOM")
            guard let otherPage = other.systemPage else { throw AppError.message("Missing second page") }
            if restarted, let entry = store.entries.first, let options = try store.pageURL(entry) {
                _ = try await otherPage.client?.call("Page.navigate", ["url": options.absoluteString])
                try await settle()
                try require(try await other.evaluate("document.title==='Extension settings fixture'") as? Bool == true,
                    "The installed extension opens its own options inside Orvlet")
            }
            // The next fixture is a browsing task with a custom source card.
            model.endBackgroundListening(clearTaskIntent: true)
            model.settings.compactLayout = .vertical
            model.settings.appearance = .light
            var task = SideTask(id: browser.id, kind: .web, title: "Native Chromium")
            // Live page observations refresh web cards from their source-bound SurfacePlan.
            var plan = SurfacePlan.webpage
            plan.markup = CardMarkup(html: "<h2>Native Chromium</h2><p>Saved page</p>", compactHTML: "Native Chromium",
                                     css: "h2{font-size:18px}", height: 100)
            task.sourceURL = model.webURL
            task.plan = plan
            model.surface = plan
            task.prefersSource = false
            task.mediaPrimary = false
            model.sideTasks = [task]
            model.selectedTaskID = task.id
            model.hasCustomSurface = true
            let anchor = NSRect(x: -15000, y: -15000, width: model.compactSize.width, height: model.compactSize.height)
            model.onResize = { _ in
                let layout = ShellLayout.place(anchor: anchor, content: model.shellContentSize, orientation: .vertical,
                    screen: NSRect(x: -18000, y: -18000, width: 5000, height: 5000), edge: .left)
                model.shellLayout = layout
                window.setFrame(layout.frame, display: false)
            }
            model.selectTask(task.id, expanded: true, preferSource: false)
            let hosting = NSHostingView(rootView: ContentView(model: model))
            hosting.sizingOptions = []
            window.contentView = hosting
            try await settle()
            window.contentView?.layoutSubtreeIfNeeded()
            let cardFrame = window.frame
            let firstCardSize = model.windowSize
            model.upsertWebTask()
            try require(model.selectedSideTask?.presentation.html == plan.markup?.html && model.windowSize == firstCardSize,
                        "A live source refresh retains the card design installed after page load")
            model.openTaskFromDoubleClick(task.id)
            try await settle()
            window.contentView?.layoutSubtreeIfNeeded()
            try require(model.shellLayout.content.size == model.preferredWebSize && native.view.window === window,
                "Double-click attaches the native browser at the saved source dimensions")
            model.rememberWebSize(NSSize(width: 620, height: 420))
            model.onResize?(model.windowSize)
            try await settle()
            let sourceFrame = window.frame
            try require(sourceFrame.width > cardFrame.width && model.shellLayout.content.size == NSSize(width: 620, height: 420),
                        "Resizing the source expands the Chromium viewport independently")
            try await snapshot(window, browser: browser, path: "/tmp/orvlet-native-shell.png")
            try await checkPointer(window, page: page)
            model.selectTask(task.id, expanded: true, preferSource: false)
            try await settle()
            try require(window.frame == cardFrame, "Returning from the native browser restores the original card frame (\(cardFrame) → \(window.frame), detail \(firstCardSize) → \(model.windowSize))")
            model.openTaskFromDoubleClick(task.id)
            try await settle()
            try require(native.view.window === window && window.frame == sourceFrame, "Reopening the source reattaches its native renderer at the remembered size")
            try await checkPointer(window, page: page)
            model.settings.reduceMotion = false
            _ = try await page.evaluate("""
                const player = document.createElement('section');
                player.id = 'testPlayer';
                player.innerHTML = `<style>
                  #testPlayer { position:relative; width:220px; height:120px }
                  #testPlayer video { position:absolute; top:18px; left:32px; width:160px; height:90px }
                  #testPlayer:fullscreen video { inset:0; width:100%; height:100%; object-fit:contain }
                  #testPlayer button { position:absolute; right:20px; bottom:24px; width:50px; height:48px }
                </style><video muted></video><button>CC</button>`;
                document.body.append(player);
                player.querySelector('button').onclick = e => { window.captionClicked = e.isTrusted };
                player.requestFullscreen();
                """, userGesture: true)
            try await settle()
            let fills = try await page.evaluate("""
                (() => {
                  const p = document.fullscreenElement, v = p?.querySelector('video')?.getBoundingClientRect();
                  return p?.matches(':fullscreen') && v?.x === 0 && v.y === 0 &&
                    v.width === innerWidth && v.height === innerHeight;
                })()
                """) as? Bool
            let playerRect = native.view.convert(native.view.bounds, to: nil)
            try require(fills == true && model.sourceIsFullscreen && window.frame == sourceFrame &&
                        playerRect == NSRect(origin: .zero, size: sourceFrame.size) &&
                        !window.styleMask.contains(.fullScreen),
                        "The site's fullscreen layout centers the video in the existing window")
            try await checkPointer(window, page: page)
            try require(try await page.evaluate("window.captionClicked === true") as? Bool == true,
                        "A native click on the visible bottom player control reaches that control")
            browser.windowPlayer.exit()
            try await settle()
            try require(try await page.evaluate("!document.fullscreenElement && testPlayer.querySelector('video').offsetLeft === 32") as? Bool == true &&
                        !model.sourceIsFullscreen && window.frame == sourceFrame, "Exiting restores the original player geometry")
            _ = try await page.evaluate("testPlayer.remove(); true")
            model.settings.reduceMotion = true
            let stale = NativeChromiumViewport(page: page, browser: native)
            stale.frame = NSRect(x: 0, y: 0, width: 640, height: 420)
            stale.presented = true
            stale.layoutSubtreeIfNeeded()
            try require(native.view.window === window, "A detached old viewport cannot steal a renderer from the current source")
            let settingsPanel = NSPanel(contentRect: NSRect(x: -14000, y: -14000, width: 420, height: 280),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            settingsPanel.isReleasedWhenClosed = false
            settingsPanel.contentView = NSHostingView(rootView: SystemBrowserSettings(model: model, engine: .constant(.builtIn))
                .padding(24).frame(width: 420, height: 280, alignment: .topLeading).background(CalmVisualStyle.windowFill(.light)))
            settingsPanel.orderBack(nil)
            try await settle()
            try await SideScreenCheck.snapshot(settingsPanel, path: "/tmp/orvlet-native-settings.png")
            settingsPanel.orderOut(nil)
            model.onResize = nil
            _ = try await page.evaluate("""
                document.body.insertAdjacentHTML('beforeend','<audio muted loop preload="auto" src="/tone.wav"></audio>'); true
                """)
            browser.setUserPlaybackPaused(false, origin: "native_check")
            await browser.applyPlaybackPolicy()
            let resumed = try await browser.action(["action": "media", "operation": "play"])
            try require(resumed["playing"] as? Bool == true, "The deletion fixture plays muted audio in its own Chromium page")
            model.commitTaskChanges()
            guard let recording = model.work.view(browser.id)?.selected else { throw AppError.message("Missing recording view") }
            let alias = try model.presentWork([recording], layout: .single, title: "Recording", destination: UUID())[0]
            if restarted {
                try model.prepareBrowserForNewTask()
                try require(model.browserSessions.parked[browser.id] === browser, "The restart pass exercises deletion of a parked player")
            }
            model.foldLibraryCard(alias)
            model.closeTask(browser.id)
            try await settle()
            let stillPlaying = try await page.evaluate("!document.querySelector('audio').paused") as? Bool
            try require(!native.closed && model.work.view(alias)?.closed != true && stillPlaying == true,
                "Closing one playback card keeps the folded second card's music playing")
            model.closeTask(alias)
            try await settle()
            try require(native.closed && browser.disposed && model.playbackCoordinator.owner != browser.id &&
                model.browserSessions.page(browser.id) == nil && !model.listedTasks.contains { $0.id == alias || $0.id == browser.id },
                "Deleting the last playback card stops its renderer and releases audio ownership")
            guard let source = model.work.artifact(recording)?.source else { throw AppError.message("Missing archived recording source") }
            model.settings.resumePlaybackOnLaunch = true
            model.restoreSessionOnLaunch(SavedSession(url: source, title: "Recording", listening: true, wasPlaying: true, taskID: browser.id))
            try require(!model.restoringSession && model.dormantLaunchSession == nil && model.browserSessions.page(browser.id) == nil,
                "A saved playing session cannot reopen a deleted recording")
            try require(native.closed && window.isVisible, "Closing an embedded page does not close its Orvlet host window")
            try require(try await other.evaluate("document.readyState==='complete'") as? Bool == true, "Closing one native task leaves another responsive")
            let staleConnection = otherPage.client
            let oldRenderer = otherPage.nativeBrowser
            otherPage.disconnectNativePage()
            _ = try await other.action(["action": "navigate", "url": "http://127.0.0.1:19244/fixture?native=reconnected"])
            let replacement = otherPage.nativeBrowser
            staleConnection?.failed?(AppError.message("Delayed failure from an old connection"))
            try await settle()
            try require(oldRenderer?.closed == true && replacement != nil && otherPage.nativeBrowser === replacement,
                "A native page reconnects without an old connection failure closing its replacement")
            try require(try await other.evaluate("location.search.includes('native=reconnected')") as? Bool == true,
                "The replacement native page remains responsive after a stale failure")
            other.updateState(["url": "about:blank#orvlet-setup", "title": ""])
            try require(other.currentURL?.query == "native=reconnected", "A temporary native tab cannot replace the saved task address")
            otherPage.disconnectNativePage()
            try await otherPage.ready()
            for _ in 0..<60 {
                if (try? await otherPage.evaluate("location.search")) as? String == "?native=reconnected" { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try require(try await otherPage.evaluate("location.search") as? String == "?native=reconnected",
                        "Reopening a disconnected page loads the original address without a second navigation command")
            if !restarted {
                let row = """
                    <yt-lockup-view-model><a href="/watch?v=test1234567">2:10</a>
                    <h3><a href="/watch?v=test1234567">Fixture song</a></h3><a href="/@artist">Artist</a></yt-lockup-view-model>
                    """
                try await serveWatchPage("<ytd-ad-slot-renderer>" + row.replacingOccurrences(of: "test1234567", with: "advert12345")
                                         + "</ytd-ad-slot-renderer>" + row, on: otherPage)
                let tracks: [MusicTrack] = try await other.navigateReading(to: "https://www.youtube.com/results?search_query=fixture",
                    script: "window.__orvlet.musicCandidates()") { value in
                    guard let rows = value as? [[String: Any]], !rows.isEmpty else { return nil }
                    return try JSONDecoder().decode([MusicTrack].self, from: JSONSerialization.data(withJSONObject: rows))
                }
                try require(tracks.count == 1 && tracks[0].id == "test1234567" && tracks[0].title == "Fixture song"
                            && tracks[0].subtitle == "Artist", "YouTube result cards supply the song and artist and skip sponsored rows")
            }
            if !restarted, let query = ProcessInfo.processInfo.environment["ORVLET_LIVE_MUSIC_QUERY"] {
                let tracks = try await YouTubeDiscovery.search(query, model: model)
                try require(!tracks.isEmpty, "The native background browser reads playable links from the live YouTube search")
            }
            if restarted, let entry = store.entries.first {
                try store.setEnabled(entry.id, false)
                try store.setKeepLogins(true)
            }
            other.dispose()
            window.orderOut(nil)
            if !restarted { checks += try await checkSongChange(model) }
            await model.nativeBrowserHost.shutdown()
            try require(!activated, "Native regression checks never activate Orvlet")
            NativeChromium.stopApplication {
                do {
                    try require(!NativeChromium.running, "Native browser views and sandboxed helpers shut down cleanly")
                    try require(NSApp.windows.allSatisfy { !$0.isVisible }, "Native regression checks leave no visible windows")
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                } catch { exit(1) }
            }
        } catch {
            model.browser.dispose(); second?.dispose(); panel?.orderOut(nil)
            await model.nativeBrowserHost.shutdown()
            try? JSONSerialization.data(withJSONObject: ["ok": false, "checks": checks, "error": error.localizedDescription]).write(to: report)
            fputs("Native check failed: \(error.localizedDescription)\n", stderr)
            NativeChromium.stopApplication { exit(1) }
        }
    }

    private static func requestedPlay(_ model: AppModel, id: UUID, receivedAt: Date) async throws {
        let request = "Play this recording"
        model.beginAmbientRequest(request, taskID: id)
        defer { model.activeRequest = nil }
        let agent = AgentController(model: model)
        agent.activeTaskID = id
        agent.currentRequest = request
        agent.requestStartedAt = receivedAt
        agent.nativeRequestActive = true
        _ = try await agent.execute("control_media", ["operation": "play"])
    }

    // Each fixture owns its page until disposal. Fulfill navigation locally.
    private static func serveWatchPage(_ markup: String, on page: SystemBrowserPage) async throws {
        try await page.ready()
        guard let client = page.client else { throw AppError.message("Missing fixture connection") }
        let previous = client.event
        client.event = { [weak client] method, params in
            guard method == "Fetch.requestPaused", let id = params["requestId"] as? String else {
                previous?(method, params)
                return
            }
            let body = params["resourceType"] as? String == "Document" ? markup : ""
            Task {
                _ = try? await client?.call("Fetch.fulfillRequest", ["requestId": id, "responseCode": 200,
                    "responseHeaders": [["name":"Content-Type","value":"text/html; charset=utf-8"]],
                    "body": Data(body.utf8).base64EncodedString()])
            }
        }
        _ = try await client.call("Fetch.enable", ["patterns": [["urlPattern": "*"]]])
    }

    private static func checkLiveYouTubeQueue(_ model: AppModel) async throws -> [String] {
        let browser = model.browser
        guard let page = browser.systemPage else { throw AppError.message("Missing queue player") }
        try await page.ready()
        let monitor = """
            window.queueProbe = {ads:0, first:null, audible:0};
            document.addEventListener('playing', e => {
              const p = e.target.closest?.('#movie_player');
              if (!p || !p.matches('.ad-showing,.ad-interrupting')) return;
              const v = e.target;
              queueProbe.ads++;
              queueProbe.first ??= {duration:v.duration, current:v.currentTime, classes:v.className,
                count:p.querySelectorAll('video').length, content:p.getPlayerResponse?.()?.videoDetails?.lengthSeconds,
                overlay:!!p.querySelector('.ytp-ad-player-overlay,.ytp-ad-text,.ytp-ad-preview-container'),
                skip:!!p.querySelector('.ytp-skip-ad-button,.ytp-ad-skip-button')};
            }, true);
            document.addEventListener('timeupdate', e => {
              const v = e.target;
              if(v.closest?.('#movie_player.ad-showing,#movie_player.ad-interrupting') &&
                 !v.paused && !v.muted && v.volume > 0 && !v.seeking) queueProbe.audible++;
            }, true);
            """
        _ = try await page.client?.call("Page.addScriptToEvaluateOnNewDocument", ["source":monitor])
        var checks: [String] = []
        var failures = 0
        try await model.playbackCoordinator.acquire(browser)
        try await page.navigate("https://www.youtube.com/watch?v=JGwWNGJdvx8&list=RDJGwWNGJdvx8&start_radio=1")
        var previous = ""
        for index in 1...6 {
            let sample = """
                (() => {
                  const p=document.querySelector('#movie_player'), v=p?.querySelector('video');
                  const r=window.ytInitialPlayerResponse;
                  return {...queueProbe, ad:window.__orvletAds?.isAd(), position:v?.currentTime, muted:v?.muted,
                    duration:v?.duration, volume:v?.volume, index:p?.getPlaylistIndex?.(),
                    watch:new URL(location.href).searchParams.get('v'),
                    paused:v?.paused, recording:p?.getVideoData?.()?.video_id,
                    slots:r?.adSlots?.length, placements:r?.adPlacements?.length,
                    ssap:!!r?.playerConfig?.ssapConfig, status:p?.getPlayerResponse?.()?.playabilityStatus?.status};
                })()
                """
            let deadline = Date().addingTimeInterval(20)
            var started = false, success = false
            var state: [String: Any] = [:]
            while Date() < deadline {
                state = try await page.evaluate(sample) as? [String: Any] ?? [:]
                if index == 1, !started, state["paused"] as? Bool == true {
                    started = true
                    _ = try? await browser.action(["action":"media","operation":"play"])
                }
                if state["ad"] as? Bool == false, let id = state["recording"] as? String, !id.isEmpty,
                   id != previous, id == state["watch"] as? String, state["paused"] as? Bool == false,
                   let time = state["position"] as? Double, time > 3, time < 15 {
                    previous = id
                    success = true
                    break
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            print("Queue sample", index, JSONText.encode(state))
            if success && (state["audible"] as? Int) == 0 && state["muted"] as? Bool == false && (state["volume"] as? Double ?? 0) > 0 {
                checks.append("YouTube playlist track " + String(index) + " advances without audible ad samples")
            } else { failures += 1 }
            guard success else { break }
            if index < 6, let duration = state["duration"] as? Double {
                _ = try await page.evaluate("window.queueProbe = {ads:0, first:null, audible:0}; true")
                _ = try await browser.action(["action":"media", "operation":"seek", "value":duration - 2])
            }
        }
        try StateMachineCheck.require(failures == 0, "All six YouTube recordings advance without audible ad samples", &checks)
        return checks
    }

    private static func checkLiveRecording(_ model: AppModel, youtube: Bool) async throws -> [String] {
        let browser = try model.browserSessions.openBackground()
        defer { model.browserSessions.close(browser.id) }
        var checks: [String] = []
        let title = youtube ? "Me at the zoo" : "DREAM FUNK"
        let id = youtube ? "jNQXAC9IVRw" : "BV18EcezwEZc"
        let duration = youtube ? 19.0 : 97.0
        let url = youtube ? "https://www.youtube.com/watch?v=" + id : "https://www.bilibili.com/zh-Hans/video/" + id + "/"
        browser.setUserPlaybackPaused(true, origin: "live_codec_check")
        _ = try await browser.action(["action": "navigate", "url": url])
        let sample = """
            (() => {
                const v = document.querySelector('video,bwp-video');
                const player = document.querySelector('#movie_player');
                return {title: document.title, page: location.pathname + location.search, time: v?.currentTime || 0,
                    recording: player?.getVideoData?.().video_id || '',
                    error: player?.getPlayerResponse?.()?.playabilityStatus?.reason || document.querySelector('.ytp-error-content-wrap')?.innerText?.slice(0,200) || '',
                    h264: MediaSource.isTypeSupported('video/mp4;codecs="avc1.42E01E"'),
                    aac: MediaSource.isTypeSupported('audio/mp4;codecs="mp4a.40.2"'),
                    duration: v?.duration || 0, width: v?.videoWidth || 0, height: v?.videoHeight || 0,
                    frames: v?.getVideoPlaybackQuality?.().totalVideoFrames || v?.webkitDecodedFrameCount || 0,
                    audioBytes: v?.webkitAudioDecodedByteCount || 0, ready: v?.readyState || 0,
                    unsupported: !!document.getElementById('bilibili-player')?.innerText.includes('不支持 HTML5'),
                    ad: window.__orvlet?.state().adPlaying === true, paused: v?.paused ?? true};
            })()
            """
        func read() async throws -> [String: Any] { try await browser.evaluate(sample) as? [String: Any] ?? [:] }
        let deadline = Date().addingTimeInterval(45)
        var page = try await read()
        while (page["ready"] as? Int ?? 0) < 2 && Date() < deadline {
            if page["unsupported"] as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(300))
            page = try await read()
        }
        print(title, "loaded", JSONText.encode(page))
        try StateMachineCheck.require(browser.systemPage?.nativeBrowser != nil
            && page["h264"] as? Bool == true && page["aac"] as? Bool == true
            && (page["page"] as? String)?.contains(id) == true
            && (!youtube || page["recording"] as? String == id)
            && (page["title"] as? String)?.localizedCaseInsensitiveContains(title) == true
            && abs((page["duration"] as? Double ?? 0) - duration) < 2 && (page["width"] as? Int ?? 0) > 0,
            title + " loads the original recording in built-in Chromium with H.264 and AAC support", &checks)
        browser.setUserPlaybackPaused(false, origin: "live_codec_check")
        await browser.applyPlaybackPolicy()
        _ = try await browser.action(["action":"media", "operation":"play"])
        let first = try await read()
        try await Task.sleep(for: .seconds(3))
        let last = try await read()
        print(title, "playback", JSONText.encode(first), JSONText.encode(last))
        try StateMachineCheck.require(last["paused"] as? Bool == false && last["ad"] as? Bool == false
            && last["page"] as? String == first["page"] as? String
            && (last["time"] as? Double ?? 0) - (first["time"] as? Double ?? 0) > 1
            && (last["frames"] as? Int ?? 0) > (first["frames"] as? Int ?? 0)
            && (last["audioBytes"] as? Int ?? 0) > (first["audioBytes"] as? Int ?? 0),
            title + " decodes both audio and advancing video frames on the original page", &checks)
        _ = try await browser.action(["action":"media", "operation":"pause"])
        let paused = try await read()
        try StateMachineCheck.require(paused["paused"] as? Bool == true, "Orvlet pauses " + title, &checks)
        return checks
    }

    private static func checkSongChange(_ model: AppModel) async throws -> [String] {
        let browser = model.browser
        defer { browser.dispose() }
        guard let page = browser.systemPage else { throw AppError.message("Missing native player") }
        let (tone, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:19244/short-tone.wav")!)
        try await serveWatchPage("<title>Fixture song</title><div id='movie_player'><audio muted controls preload='auto' src='data:audio/wav;base64," + tone.base64EncodedString() + "'></audio></div>", on: page)
        let old = MusicTrack(id: "orvlet-old1", title: "Earlier song")
        let queued = MusicTrack(id: "orvlet-next", title: "Up next")
        let song = MusicTrack(id: "orvlet-new1", title: "New song", searchQuery: "New song", styleSelection: false)
        var player = SideTask(id: browser.id, kind: .web, title: old.title)
        player.musicSessionRole = .shared
        player.listening = true
        player.musicQueue = MusicQueue(upcoming: [queued], volume: 0, muted: true)
        model.sideTasks = [player]
        try await model.playMusicTrack(old, id: player.id)
        try await model.performMusicControl(player.id, operation: "pause")

        let request = "Play New song"
        model.beginAmbientRequest(request, taskID: player.id)
        defer { model.activeRequest = nil }
        let agent = AgentController(model: model)
        agent.currentRequest = request
        agent.nativeRequestActive = true
        try agent.bindMusicRequest()
        let selection = MusicRequest(query: song.title, selection: .song, placement: .replace)
        let tracks = try YouTubeDiscovery.validateSelection([song.id], candidates: [old, song], request: selection)
        _ = try await agent.applyMusicSelection(tracks, request: selection, revision: agent.steeringRevision, start: Date())
        let state = MusicPlayback(try await agent.verifiedPlayback(requireAudible: false))
        let queue = model.sideTasks.first { $0.id == player.id }?.musicQueue
        var checks: [String] = []
        try StateMachineCheck.require(model.requestPageID == player.id && model.browser === browser
            && model.sideTasks.filter(\.isMusicSession).map(\.id) == [player.id]
            && state.playing && state.muted && state.videoID == song.id
            && queue?.current?.id == song.id && queue?.previous.last?.id == old.id && queue?.upcoming.map(\.id) == [queued.id],
            "A new song advances muted in the same paused player, retaining the previous song and Up next", &checks)
        return checks
    }

    private static func checkPendingPlayback(_ model: AppModel) async throws -> [String] {
        let browser = BrowserController(model: model)
        defer { browser.dispose() }
        guard let page = browser.systemPage else { throw AppError.message("Missing native player") }
        browser.waitForInterface()
        _ = try await browser.action(["action":"navigate", "url":"http://127.0.0.1:19244/fixture"])
        guard let client = page.client else { throw AppError.message("Missing local renderer") }
        _ = try await page.evaluate("""
            document.body.innerHTML = '<button style="position:fixed;inset:0;width:100%;height:100%">Switch</button>' +
              '<audio id="first" loop src="/short-tone.wav"></audio><audio id="last" loop src="/short-tone.wav"></audio>';
            document.querySelector('button').onclick = e => {
              window.trustedSwitch = e.isTrusted && navigator.userActivation.isActive;
              const a = document.getElementById('first'), b = document.getElementById('last');
              const first = a.play();
              a.pause();
              window.started = Promise.allSettled([first, b.play()]);
            };
            true
            """)
        for type in ["mousePressed", "mouseReleased"] {
            _ = try await client.call("Input.dispatchMouseEvent", ["type":type, "x":20, "y":20, "button":"left", "clickCount":1])
        }
        var checks: [String] = []
        try StateMachineCheck.require(try await page.evaluate(
            "window.trustedSwitch && Array.from(document.querySelectorAll('audio')).every(m => m.paused)") as? Bool == true,
            "A trusted track switch waits for the playback handoff", &checks)
        browser.setUserPlaybackPaused(false, origin: "native_check")
        await browser.applyPlaybackPolicy()
        let active = try await page.evaluate("""
            started.then(() => Array.from(document.querySelectorAll('audio')).filter(m => !m.paused).map(m => m.id).join(','))
            """) as? String
        print("Same-page audio after held switch: \(active ?? "unavailable")")
        try StateMachineCheck.require(active == "last", "A paused pending track stays paused when playback is granted", &checks)
        return checks
    }

    private static func checkSinglePlayer(_ model: AppModel) async throws -> [String] {
        let browser = BrowserController(model: model)
        defer { browser.dispose() }
        guard let page = browser.systemPage else { throw AppError.message("Missing native player") }
        let (tone, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:19244/short-tone.wav")!)
        let src = "data:audio/wav;base64," + tone.base64EncodedString()
        try await serveWatchPage("""
            <title>One recording</title>
            <audio id="preview" controls loop preload="auto" src="\(src)"></audio>
            <div id="movie_player"><audio id="song" loop preload="auto" src="\(src)"></audio></div>
            <script>
            function bindPlayer() {
                const player = document.getElementById('movie_player'), song = player.querySelector('audio');
                player.playVideo = () => song.play();
                player.pauseVideo = () => song.pause();
            }
            bindPlayer();
            </script>
            """, on: page)
        _ = try await browser.action(["action":"navigate", "url":"https://www.youtube.com/watch?v=orvlet-test"])
        var checks: [String] = []
        func activeAfter(_ operation: String) async throws -> String {
            _ = try await browser.action(["action":"media", "operation":operation])
            try await Task.sleep(for: .milliseconds(100))
            let active = try await page.evaluate("""
                [...document.querySelectorAll('audio')].filter(m => !m.paused && !m.muted && m.volume > 0 && m.readyState >= 2)
                    .map(m => m.id).join(',')
                """) as? String
            print("Same-page audio after \(operation): \(active ?? "unavailable")")
            return active ?? "unavailable"
        }
        var states: [String] = []
        for operation in ["play", "play", "pause", "toggle"] {
            states.append(try await activeAfter(operation))
        }
        _ = try await page.evaluate("""
            (() => {
                const old = document.getElementById('movie_player'), next = old.cloneNode(true);
                old.id = 'previous-player';
                next.querySelector('audio').id = 'next-song';
                document.body.append(next);
                bindPlayer();
                return true;
            })()
            """)
        let switched = try await activeAfter("play")
        try StateMachineCheck.require(states == ["song", "song", "", "song"],
            "Play, retry, pause and toggle address only the main player while a preview is present", &checks)
        try StateMachineCheck.require(switched == "next-song",
            "Replacing a player in the same page stops the previous recording", &checks)
        _ = try await browser.action(["action":"media", "operation":"volume", "value":0.31])
        try StateMachineCheck.require(try await page.evaluate("""
            document.getElementById('next-song').volume === 0.31 && document.getElementById('preview').volume === 1
            """) as? Bool == true, "Volume follows the replacement recording and leaves the preview alone", &checks)
        _ = try await browser.action(["action":"media", "operation":"pause"])
        _ = try await page.evaluate("document.getElementById('movie_player').replaceChildren(); true")
        let empty = try await browser.observe()
        try StateMachineCheck.require(empty["hasMedia"] as? Bool == false,
            "An empty main player never advertises the unrelated preview as a playable recording", &checks)
        return checks
    }

    private static func checkYouTubeAdSkipping(_ model: AppModel) async throws -> [String] {
        let browser = BrowserController(model: model)
        defer { browser.dispose() }
        guard let page = browser.systemPage else { throw AppError.message("Missing native player") }
        let markup = """
            <script>
            var ytInitialPlayerResponse = {
              videoDetails:{videoId:new URL(location.href).searchParams.get('v')},
              streamingData:{formats:[1]}, captions:{track:'original'},
              adPlacements:[{}], playerAds:[{}], adSlots:[{}]
            };
            window.firstPlayer = {
              ads:['adPlacements','playerAds','adSlots'].filter(k=>k in ytInitialPlayerResponse).length,
              id:ytInitialPlayerResponse.videoDetails.videoId,
              intact:ytInitialPlayerResponse.streamingData.formats[0]===1 && ytInitialPlayerResponse.captions.track==='original'
            };
            </script>
            <title>Chillhop Café</title><div id="movie_player" class="html5-video-player ad-showing">
            <video></video><button class="ytp-skip-ad-button" disabled onclick="wrong++">Wait</button>
            <a class="ytp-skip-ad-button" onclick="wrong++">Shop now</a>
            <button class="ytp-skip-ad-button-modern" onclick="skips++">Skip</button></div>
            <script>window.skips=0;window.wrong=0;window.playingAd=false;
            navigator.mediaSession.metadata=new MediaMetadata({title:'Sponsor slogan'});
            Object.defineProperty(document.querySelector('video'),'paused',{get:()=>!playingAd});
            </script>
            """
        try await serveWatchPage(markup, on: page)
        try await page.navigate("https://www.youtube.com/watch?v=orvlet-fixture")
        var checks: [String] = []
        func expect(_ expression: String, _ label: String) async throws {
            for _ in 0..<50 {
                if (try? await page.evaluate(expression)) as? Bool == true {
                    try StateMachineCheck.require(true, label, &checks)
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw AppError.message(label)
        }
        try await expect("firstPlayer.ads===0 && firstPlayer.intact && firstPlayer.id==='orvlet-fixture'",
            "The first inline YouTube player receives the recording and captions without pre-roll placements")
        let playlist = """
            (() => {
              const track = {videoDetails:{videoId:'next'}, streamingData:{formats:[1]}, adSlots:[1], playerAds:[2]};
              const next = JSON.parse(JSON.stringify({playerResponse:track, adSlots:[3]}));
              return next.playerResponse.streamingData.formats[0]===1 && next.adSlots[0]===3 &&
                !next.playerResponse.adSlots && !next.playerResponse.playerAds && !JSON.parse(JSON.stringify(track)).adSlots;
            })()
            """
        try await expect(playlist, "YouTube playlist updates filter only the next recording's ad fields without reloading")
        try await expect("window.__orvlet?.state().adPlaying && window.__orvlet.state().title==='Chillhop Café' && skips===0",
            "Native Chromium recognizes a paused YouTube ad and displays the video's title instead of sponsor metadata")
        model.settings.blockAds = false
        defer { model.settings.blockAds = true }
        try await Task.sleep(for: .milliseconds(1400))
        _ = try await page.evaluate("playingAd=true")
        try await Task.sleep(for: .milliseconds(1400))
        try await expect("skips===0 && wrong===0", "Turning skipping off leaves the playing ad and its links untouched")
        try await expect("!(\(playlist))", "Disabling filtering leaves in-page playlist responses intact")
        try await page.navigate("https://www.youtube.com/watch?v=disabled")
        try await expect("firstPlayer.id==='disabled' && firstPlayer.ads===3 && firstPlayer.intact",
            "Disabling skipping preserves the next page's original ad configuration")
        _ = try await page.evaluate("playingAd=true")
        model.settings.blockAds = true
        try await expect("skips>0 && wrong===0", "The native renderer clicks the available Skip button after it is enabled")
        _ = try await page.evaluate("""
            const player = document.querySelector('#movie_player'), clip = player.querySelector('video');
            player.querySelector('button.ytp-skip-ad-button-modern').remove();
            player.getPlayerResponse = () => ({videoDetails:{videoId:'disabled', lengthSeconds:'262'}});
            window.clipTime = 0; window.clipLength = 197;
            Object.defineProperties(clip, {
              duration:{get:()=>clipLength}, currentTime:{get:()=>clipTime, set:t=>clipTime=t},
              seekable:{get:()=>({length:1,end:()=>clipLength})}
            });
            clip.dispatchEvent(new Event('playing')); true
            """)
        try await expect("clip.muted && clipTime===197", "A playing ad without a skip button is silenced and finished on its own timeline")
        _ = try await page.evaluate("clipLength=262.5; clipTime=1; clip.dispatchEvent(new Event('playing')); true")
        try await Task.sleep(for: .milliseconds(350))
        try await expect("clipTime===1", "A lingering ad class cannot seek the actual recording")
        _ = try await page.evaluate("player.classList.remove('ad-showing'); true")
        try await expect("!clip.muted && clipTime===1", "The recording regains sound and keeps its position after an ad")
        for id in ["second", "third"] {
            try await page.navigate("https://www.youtube.com/watch?v=" + id)
            try await expect("firstPlayer.id==='\(id)' && firstPlayer.ads===0 && firstPlayer.intact",
                "Queued YouTube recording \(id) filters placements before player startup")
        }
        try await page.navigate("https://fixture.invalid/watch?v=other")
        try await expect("firstPlayer.id==='other' && firstPlayer.ads===3 && firstPlayer.intact",
            "Another site's player data stays untouched")
        return checks
    }

    private static func checkReminderAudio(_ model: AppModel, page: SystemBrowserPage, owner: UUID) async throws -> [String] {
        var checks: [String] = []
        func waitFor(_ expression: String, _ label: String) async throws {
            let deadline = Date().addingTimeInterval(6)
            repeat {
                if try await page.evaluate(expression) as? Bool == true {
                    try StateMachineCheck.require(true, label, &checks)
                    return
                }
                try await Task.sleep(for: .milliseconds(30))
            } while Date() < deadline
            let state = try? await page.evaluate("JSON.stringify({paused:clip.paused,muted:clip.muted,volume:clip.volume,output:outputVolume(),lowest:lowestOutput})")
            throw AppError.message("\(label) (\(state as? String ?? "unavailable"))")
        }
        func post(_ event: UUID) {
            model.presentCardReminder(owner, eventID: event, message: "Fixture finished",
                                      intensity: .gentle, persistence: .persistent)
        }
        let originalSound = model.settings.alarmSound
        model.settings.alarmSound = .ripples
        // Chromium's native-check process also has --mute-audio. Both output devices stay silent.
        model.playsMutedReminderForCheck = true
        defer {
            model.removeReminders { $0.owner == owner }
            model.stopReminderSound()
            model.playsMutedReminderForCheck = false
            model.settings.alarmSound = originalSound
        }
        _ = try await page.evaluate("""
            window.clip = document.querySelector('audio');
            window.outputVolume = () => Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'volume').get.call(clip);
            window.lowestOutput = outputVolume();
            clip.addEventListener('volumechange', () => { window.lowestOutput = Math.min(lowestOutput, outputVolume()) });
            clip.loop = true;
            clip.muted = true;
            true
            """)
        let muted = UUID()
        post(muted)
        try await Task.sleep(for: .milliseconds(400))
        try await waitFor("!clip.paused && clip.muted && Math.abs(lowestOutput - 0.37) < 0.01",
                          "A reminder leaves muted playing music and its volume alone")
        model.dismissReminder(muted)
        _ = try await page.evaluate("clip.muted = false; window.startedAt = clip.currentTime; true")
        let first = UUID()
        post(first)
        try await waitFor("!clip.paused && clip.currentTime > startedAt && outputVolume() > 0 && outputVolume() < 0.18 && Math.abs(clip.volume - 0.37) < 0.01",
                          "A persistent cue lowers Chromium's actual output while music advances at the selected volume setting")
        try await model.performMusicControl(owner, operation: "volume", value: 0.63)
        try await waitFor("Math.abs(clip.volume - 0.63) < 0.01 && Math.abs(outputVolume() - 0.063) < 0.005",
                          "Changing the card's volume during cue immediately adjusts the quieter output")
        let replacement = UUID()
        post(replacement)
        guard let ringing = model.activeReminderSounds[.event(.persistent)]?.player else {
            throw AppError.message("The alarm failed to start")
        }
        model.dismissReminder(replacement)
        try StateMachineCheck.require(model.activeReminderSounds[.event(.persistent)]?.eventID == first && ringing.loops,
                                      "Confirming the newest alarm hands the ringing player to the remaining reminder", &checks)
        ringing.currentTime = ringing.duration - 0.25
        try await Task.sleep(for: .milliseconds(900))
        try StateMachineCheck.require(ringing.isPlaying && ringing.currentTime < 2,
                                      "The native alarm loops across the end of the ringtone", &checks)
        try await waitFor("!clip.paused && Math.abs(outputVolume() - 0.063) < 0.005",
                          "Music stays at ten percent between rings until the last alarm is acknowledged")
        model.dismissReminder(first)
        try await waitFor("!clip.paused && !clip.muted && Math.abs(outputVolume() - 0.63) < 0.005",
                          "Confirming the last alarm restores the latest volume without restarting playback")
        let acknowledged = UUID()
        post(acknowledged)
        try await waitFor("outputVolume() < 0.25", "An audible reminder ducks music before acknowledgement")
        model.dismissReminder(acknowledged)
        try await Task.sleep(for: .milliseconds(700))
        try StateMachineCheck.require(try await page.evaluate("!clip.paused && Math.abs(outputVolume() - 0.63) < 0.005") as? Bool == true,
                                      "Acknowledging mid-phrase releases music before the chime would have finished", &checks)
        model.settings.alarmSound = .slowRise
        let longAlarm = UUID()
        model.presentCardReminder(owner, eventID: longAlarm, message: "Timer finished", intensity: .strong, persistence: .persistent)
        guard let phrase = model.activeReminderSounds[.event(.persistent)]?.player else {
            throw AppError.message("The long alarm failed to start")
        }
        let message = UUID()
        model.presentCardReminder(owner, eventID: message, message: "Saved", persistence: .brief)
        try await Task.sleep(for: .milliseconds(3300))
        try StateMachineCheck.require(phrase.isPlaying && phrase.currentTime > 3 && model.activeReminderSounds[.event(.brief)] == nil,
                                      "A short message finishes independently and the strongest repeat lets Slow Rise play past three seconds", &checks)
        try await waitFor("outputVolume() < 0.25", "Music stays ducked until the remaining alarm is acknowledged")
        model.dismissReminder(message)
        model.dismissReminder(longAlarm)
        try await waitFor("Math.abs(outputVolume() - 0.63) < 0.005", "Acknowledging the long alarm restores the selected music volume")
        model.settings.alarmSound = .silent
        _ = try await page.evaluate("window.lowestOutput = outputVolume(); true")
        let silent = UUID()
        post(silent)
        try await Task.sleep(for: .milliseconds(500))
        try await waitFor("!clip.paused && Math.abs(lowestOutput - 0.63) < 0.005",
                          "A silent reminder leaves playing music at full selected volume")
        model.dismissReminder(silent)
        try await model.performMusicControl(owner, operation: "pause")
        model.settings.alarmSound = .ripples
        let paused = UUID()
        post(paused)
        try await Task.sleep(for: .milliseconds(400))
        try await waitFor("clip.paused && !clip.muted && Math.abs(lowestOutput - 0.63) < 0.005",
                          "A cue leaves paused music paused at its last volume")
        model.dismissReminder(paused)
        return checks
    }

    private static func checkPointer(_ window: NSWindow, page: SystemBrowserPage) async throws {
        guard let root = window.contentView, let view = page.nativeBrowser?.view else {
            throw AppError.message("Missing browser surface for pointer check")
        }
        let rect = view.convert(view.bounds, to: nil)
        for point in [NSPoint(x: 37, y: 67), NSPoint(x: rect.width - 45, y: rect.height - 48)] {
            _ = try await page.evaluate("""
                window.orvletProbe = null;
                document.addEventListener('pointerdown', e => {
                  if (e.isTrusted) window.orvletProbe = [e.clientX, e.clientY];
                }, {once:true, capture:true}); true
                """)
            let location = NSPoint(x: rect.minX + point.x, y: rect.maxY - point.y)
            guard let hit = root.hitTest(root.superview?.convert(location, from: nil) ?? location),
                hit.isDescendant(of: view) else { throw AppError.message("Shell intercepted webpage click at \(point)") }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { hit.mouseDown(with: event) } else { hit.mouseUp(with: event) }
            }
            var received: [Double] = []
            for _ in 0..<50 {
                if let result = try await page.evaluate("window.orvletProbe") as? [Double] { received = result; break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard received.count == 2, abs(received[0] - point.x) <= 1, abs(received[1] - point.y) <= 1 else {
                throw AppError.message("Webpage click at \(point) reached \(received), viewport \(rect)")
            }
        }
    }

    /// AppKit's cache excludes accelerated Chromium layers. Compose the actual
    /// shell capture with the actual compositor capture at its measured NSView
    /// bounds; this is a QA artifact, never the application's presentation path.
    private static func snapshot(_ window: NSWindow, browser: BrowserController, path: String) async throws {
        guard let content = window.contentView, let native = browser.systemPage?.nativeBrowser,
            let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds),
            let bytes = Data(base64Encoded: try await browser.screenshot()), let page = NSImage(data: bytes) else {
            throw AppError.message("Could not capture the native shell")
        }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let image = NSImage(size: content.bounds.size)
        image.addRepresentation(bitmap)
        var rectangle = native.view.convert(native.view.bounds, to: content)
        if content.isFlipped { rectangle.origin.y = content.bounds.height - rectangle.maxY }
        image.lockFocus()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: rectangle, xRadius: 10, yRadius: 10).addClip()
        page.draw(in: rectangle, from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let result = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        try result.write(to: URL(fileURLWithPath: path))
    }
}
#endif
