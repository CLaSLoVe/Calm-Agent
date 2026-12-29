#if DEBUG
import AppKit
import WebKit

@MainActor
enum WebKitSessionCheck {
    // An opt-in interval for measuring the app and its WebKit services externally.
    private static func sample(_ phase: String) async throws {
        guard ProcessInfo.processInfo.environment["ORVLET_WEBKIT_SAMPLE"] == "1" else { return }
        FileHandle.standardOutput.write(Data("WEBKIT_SAMPLE \(getpid()) \(phase)\n".utf8))
        try await Task.sleep(for: .seconds(2))
    }

    static func run(_ checks: inout [String]) async throws {
        let focus = BackgroundFocusCheck()
        let suite = "orvlet.web-session." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let url = "http://127.0.0.1:19244/session-player"
        var task = SideTask(kind: .web, title: "Radio")
        task.sourceURL = url
        task.listening = true
        task.hasMedia = true
        var note = SideTask(kind: .result, title: "Field notes")
        note.scratchpad = .note("Orion")
        let entry = SavedSession(url: url, title: task.title, position: 3, volume: 0.31,
                                 mediaType: "audio", listening: true, wasPlaying: true, taskID: task.id)
        defaults.set(try SavedTaskList().encoded([task, note]), forKey: "sideTasks.v1")
        SessionStore(defaults: defaults).put(entry)
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.allowAgents = false
        model.settings.autoAdapt = false
        model.settings.restoreLastSession = true
        model.settings.resumePlaybackOnLaunch = false
        model.settings.messageSound = .silent
        model.predictionEngine.enabled = false
        // WebKit only starts requesting media once the player belongs to a window.
        let shell = UserActivityCheck.mount(model)
        defer {
            shell.orderOut(nil)
            shell.contentView = nil
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            for page in model.liveBrowsers { page.dispose() }
            defaults.removePersistentDomain(forName: suite)
        }
        model.start()
        await model.restoreTask?.value
        UserActivityCheck.arrange(model, in: shell)
        try await Task.sleep(for: .milliseconds(400))
        guard let player = model.browserSessions.page(task.id) else { throw AppError.message("Missing player") }
        try await GoalProtocolCheck.waitFor { player.webView.window === shell }
        let loaded = try await player.observe()
        try StateMachineCheck.require(loaded["url"] as? String == url && loaded["playing"] as? Bool == false &&
            abs((loaded["currentTime"] as? Double ?? -1) - entry.position) < 0.1,
            "The saved page is loaded and paused at the saved position before the first click", &checks)
        try StateMachineCheck.require(model.quickTasks.contains { $0.id == task.id && !$0.playing } &&
            model.quickTasks.contains { $0.id == note.id && $0.scratchpad == note.scratchpad },
            "Restart preserves the paused player and a separate note", &checks)
        try await sample("idle")
        model.controlMedia(task.id, operation: "play")
        await model.musicJobs[task.id]?.value
        try await GoalProtocolCheck.waitFor { (try await player.observe())["playing"] as? Bool == true }
        let before = try await player.observe()
        let switched = model.selectTask(note.id, expanded: true) && model.selectedTaskID == note.id
        try await Task.sleep(for: .milliseconds(350))
        let after = try await player.observe()
        try StateMachineCheck.require(switched && player === model.browserSessions.page(task.id) &&
            model.selectTask(task.id, expanded: true), "Switching to the note and back keeps the same player", &checks)
        let resumed = MusicPlayback.advances(from: before, to: after) &&
            (before["currentTime"] as? Double ?? 0) >= 2.9 && abs((after["volume"] as? Double ?? 0) - 0.31) < 0.01
        print("Player position", before["currentTime"] ?? -1, after["currentTime"] ?? -1, "volume", after["volume"] ?? -1)
        _ = try await player.evaluate("""
            (() => {
                const full = window.__orvlet.observe.bind(window.__orvlet);
                window.scans = 0;
                window.__orvlet.observe = (...args) => { window.scans++; return full(...args); };
                return true;
            })()
            """)
        try await model.performMusicControl(task.id, operation: "volume", value: 0.26)
        try await model.performMusicControl(task.id, operation: "pause")
        let scans = try await player.evaluate("window.scans") as? Int
        let stopped = try await player.observe()
        try StateMachineCheck.require(stopped["playing"] as? Bool == false &&
            abs((stopped["volume"] as? Double ?? 0) - 0.26) < 0.01,
            "The restored player changes volume and pauses", &checks)
        try await sample("loaded")

        // A long-lived page replaces result panels while another input remains editable.
        _ = try await player.evaluate("""
            (() => {
                document.querySelector('input[name=q]').value = 'unsent';
                window.removedRows = [];
                window.renderPanel = i => {
                    const section = document.createElement('section');
                    section.innerHTML = '<button>Open</button><output>Reading</output>';
                    section.querySelector('button').onclick = () => window.opened = i;
                    document.body.append(section);
                    const observation = window.__orvlet.observe('Reading');
                    const id = observation.elements.find(e => e.label === 'Open').id;
                    if (!i) {
                        window.firstRow = id;
                        window.persistent = observation.elements.find(e => e.label === 'Next item').id;
                    }
                    window.lastRow = id;
                    if (i < 24) {
                        section.preview = new Uint8Array(3 * 1024 * 1024).fill(i+1);
                        window.removedRows.push(new WeakRef(section));
                        section.remove();
                    }
                };
                return true;
            })()
            """)
        for index in 0...24 {
            _ = try await player.evaluate("window.renderPanel(\(index)); true")
        }
        try await Task.sleep(for: .milliseconds(600))
        try await sample("replaced")
        let retained = try await player.evaluate("removedRows.filter(ref => ref.deref()).length") as? Int
        print("Detached panels still reachable at sample: \(retained ?? -1)/24")
        let result = try await player.webView.callAsyncJavaScript("""
            let rejected = false;
            try { await window.__orvlet.act({action:'click',id:firstRow,name:'Open',role:'button'}); } catch { rejected = true; }
            if (!rejected || window.opened !== undefined) return false;
            await window.__orvlet.act({action:'click',id:persistent});
            await window.__orvlet.act({action:'click',id:lastRow});
            return window.opened === 24 && document.querySelector('#result').textContent === 'Track Two'
                && document.querySelector('input[name=q]').value === 'unsent';
            """, arguments: [:], in: nil, contentWorld: .page)
        try StateMachineCheck.require(result as? Bool == true, "Removed controls cannot click their replacement and a draft survives", &checks)
        checks += try await BrowserReadCheck.run(model)
        shell.orderOut(nil)
        try StateMachineCheck.require(!focus.tookFocus && NSApp.windows.allSatisfy { !$0.isVisible },
            "WebKit session checks stay in the background", &checks)
        try StateMachineCheck.require(resumed, "One play action restores the volume and advances from the saved position", &checks)
        try StateMachineCheck.require(scans == 0, "Player commands verify the effect without scanning the whole document", &checks)
    }
}
#endif
