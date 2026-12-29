#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum ResponsivenessCheck {
    static func run(_ checks: inout [String]) async throws {
        var windows = [NSWindow]()
        let prompts = OperationPrompts { windows.append($0) }
        let trial = FreshExperiment(operationPrompts: prompts)
        defer { prompts.cancelAll(); trial.finish() }
        let model = trial.model
        model.settings.commandBarLanguage = .english
        let delegate = AppDelegate(model: model)
        let menu = delegate.makeStatusMenu()
        func require(_ ok: Bool, _ detail: String) throws {
            try StateMachineCheck.require(ok, detail, &checks)
        }
        let unused = BrowserController(model:model)
        let blank = unused.currentURL == nil
        let bar = NSHostingView(rootView: SourceNavigationBar(model:model,taskBrowser:unused))
        bar.frame = NSRect(x:0,y:0,width:320,height:26)
        bar.layoutSubtreeIfNeeded()
        try require(bar.window == nil && unused.loadedWebView == nil,
                    "Laying out a source address bar observes the page without creating one")
        unused.waitForInterface()
        await unused.applyPlaybackGate()
        unused.dispose()
        try require(blank && unused.loadedWebView == nil && unused.disposed,
                    "Page identity, playback policy and shutdown need no web process for an unused page")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let (starts, signal) = AsyncStream<Bool>.makeStream()
        let renderer = WebRenderer {
            signal.yield(!Thread.isMainThread)
            _ = release.wait(timeout: .now() + 3)
            signal.finish()
        }
        let stopped = Task { try await renderer.wait() }
        let kept = Task { try await renderer.wait() }
        var events = starts.makeAsyncIterator()
        let background = await events.next()
        let waiting = AppModel.projectDisplayDeadline(renderer:renderer)
        await Task.yield()
        stopped.cancel()
        do {
            try await stopped.value
            throw PipelineFailure.execution
        } catch is CancellationError {}
        menu.update()
        try require(background == true && !renderer.ready && menu.items.contains {
            $0.action == #selector(AppDelegate.quit) && $0.isEnabled
        }, "Cold page preparation leaves Quit active and a cancelled caller can leave immediately")
        release.signal()
        try await kept.value
        try await renderer.wait()
        let extra = await events.next()
        try require(renderer.ready && extra == nil, "Concurrent pages share one preparation even if the first is cancelled")
        let prepared = AppModel.projectDisplayDeadline(renderer:renderer)
        try require(waiting > prepared && waiting <= .now + .seconds(10) && prepared <= .now + .seconds(4),
                    "Cold display preparation has bounded time beyond the normal window verification limit")
        func prompt(_ count: Int) async throws -> NSWindow {
            try await GoalProtocolCheck.waitFor { windows.count == count }
            menu.update()
            guard let window = windows.last, !window.isVisible, NSApp.modalWindow == nil,
                  menu.items.allSatisfy({ $0.target === delegate && $0.isEnabled }),
                  menu.items.contains(where: { $0.action == #selector(AppDelegate.quit) }) else {
                throw AppError.message("A pending prompt disabled the status menu")
            }
            return window
        }
        func press(_ window: NSWindow, _ title: String, text: String? = nil) throws {
            func controls(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(controls) }
            guard let content = window.contentView else { throw PipelineFailure.presentation }
            let views = controls(content)
            if let text {
                guard let field = views.compactMap({ $0 as? NSTextField }).first(where: \.isEditable) else {
                    throw AppError.message("Missing editable field in prompt")
                }
                field.stringValue = text
            }
            guard let button = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
                throw AppError.message("Missing prompt action " + title)
            }
            button.performClick(nil)
        }

        let card = SideTask(kind: .web, title: "Reading desk")
        let other = SideTask(kind: .timer, title: "Sketch break")
        model.sideTasks = [card, other]
        model.commitTaskChanges()
        model.promptLibraryRename(card.id)
        let edit = try await prompt(1)
        model.promptLibraryRename(card.id)
        await Task.yield()
        try press(edit, "Save", text: "Reading list")
        try await GoalProtocolCheck.waitFor { model.libraryMetadata[card.id]?.name == "Reading list" }
        try require(windows.count == 1 && model.libraryMetadata[other.id]?.name == nil,
                    "Editing is modeless, duplicate clicks coalesce and only the bound card changes")
        model.promptLibraryRename(card.id)
        let older = try await prompt(2)
        model.renameLibraryCard(card.id, to: "More recent")
        try press(older, "Save", text: "Outdated")
        try await GoalProtocolCheck.waitFor { model.lastActionError != nil }
        try require(model.libraryMetadata[card.id]?.name == "More recent", "A delayed edit cannot overwrite a newer name")
        model.lastActionError = nil
        model.requestAddress()
        try press(try await prompt(3), "Open", text: "missing host")
        let retry = try await prompt(4)
        model.browserRevision += 1
        try press(retry, "Open", text: "https://example.invalid")
        try await GoalProtocolCheck.waitFor { model.lastActionError != nil }
        try require(model.webURL.isEmpty && NSApp.modalWindow == nil, "Invalid addresses remain editable and stale navigation is rejected")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("checks-" + trial.suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample.txt")
        try Data("sample".utf8).write(to: file)
        await model.acceptPickedFiles([file, root], to: card.id, composer: false)
        let staged = try FileManager.default.contentsOfDirectory(atPath: model.attachmentStore.directory.path)
        try require(staged.isEmpty && model.attachments(for: card.id).isEmpty, "A failed batch leaves no attachment or staged file")
        await model.acceptPickedFiles([file], to: card.id, composer: false)
        model.barMode = .newTask
        model.commandPanelVisible = true
        await model.acceptPickedFiles([file], to: nil, composer: true)
        await model.acceptPickedFiles([file], to: UUID(), composer: false)
        try require(model.attachmentDrafts.keys.count == 1 && model.attachments(for: card.id).first?.name == "sample.txt",
                    "Picked files reach the original owner only, never a different draft or missing card")
        model.commandPanelVisible = false
        let reset = AgentMemoryReset(root: root, defaults: model.preferences, domain: trial.suite)
        let exclusive = try reset.acquire(exclusive: true)
        let before = ContinuousClock.now
        let denied = try? reset.enter()
        close(exclusive)
        if let denied { close(denied) }
        try require(denied == nil && before.duration(to: .now) < .seconds(1), "A busy profile fails closed without blocking startup")
        let reopened = try reset.enter()
        close(reopened)
        let store = LocalCredentials(directory: root.appendingPathComponent("Temporary"))
        try store.save("first", account: "fixture")
        let fd = open(root.appendingPathComponent("Temporary/.credentials.lock").path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw PipelineFailure.execution }
        let start = ContinuousClock.now
        var rejected = false
        do { try store.save("second", account: "fixture") }
        catch ModelAccessError.authorizationPending { rejected = true }
        flock(fd, LOCK_UN)
        let current = try store.load("fixture")
        try require(rejected && current == "first" && start.duration(to: .now) < .seconds(1),
                    "Key store contention leaves the original value intact and the menu responsive")
        try store.save("second", account: "fixture")
        try require(try store.load("fixture") == "second", "Saving works as soon as the other writer releases its lock")

        #if canImport(Sparkle)
        let updates = model.updates
        updates.start(model)
        model.busy = true
        var installs = 0
        updates.resume { installs += 1 }
        updates.resume { installs += 100 }
        try press(try await prompt(5), "Later")
        try await GoalProtocolCheck.waitFor { !updates.checking }
        try require(installs == 0 && updates.deferred != nil, "Deferring a restart keeps the update and all tasks")
        guard let install = updates.deferred else { throw PipelineFailure.execution }
        updates.resume(install)
        try press(try await prompt(6), "Update and restart")
        try await GoalProtocolCheck.waitFor { installs > 0 }
        try require(installs == 1 && updates.deferred == nil, "A restart proceeds exactly once after explicit confirmation")
        model.busy = false
        #endif

        let retained = RequestRun(model: model)
        retained.editingCards.insert(other.id)
        retained.job = Task {}
        model.commandRuns.append(retained)
        await retained.job?.value
        let blocked = await model.moveCardsToTrash([other.id], offerUndo: false)
        try require(blocked.isEmpty && model.sideTasks.contains { $0.id == other.id },
                    "A retained finished owner cannot spin the event loop or delete a card")
        model.commandRuns.removeAll { $0 === retained }
        let removed = await model.moveCardsToTrash([other.id], offerUndo: false)
        try require(removed == [other.id] && model.sideTasks.contains { $0.id == card.id },
                    "After the owner leaves a new confirmation can delete just that card")

        let wait = TerminationWait()
        let first = wait.begin(), second = wait.begin()
        var replies = 0
        let decision = wait.decision(timeout: 0.8) { replies += 1 }
        first(); first()
        try require(decision == .terminateLater && replies == 0, "A duplicate cleanup reply cannot release another operation")
        second(); second()
        try require(replies == 1, "The last cleanup replies to AppKit exactly once")
        let stalled = TerminationWait()
        let late = stalled.begin()
        _ = stalled.decision(timeout: 0.1) { replies += 1 }
        try await GoalProtocolCheck.waitFor { replies == 2 }
        late()
        try require(replies == 2 && stalled.decision { replies += 1 } == .terminateNow,
                    "Late completions cannot keep the app open or reply again")
        prompts.cancelAll()
        let ignored = try? await prompts.answer(NSAlert(), until: .now + .milliseconds(50))
        try require(ignored == nil && NSApp.modalWindow == nil && windows.allSatisfy { !$0.isVisible },
                    "No delayed action can open an approval while quitting")
    }
}

/// A real menu action and AppKit termination loop in a separate, windowless process.
@MainActor
final class BackgroundQuitCheck: NSObject, NSApplicationDelegate {
    private let stalled = CommandLine.arguments.contains("--stalled-cleanup")
    private let system = CommandLine.arguments.contains("--system-quit")
    private let wait = TerminationWait()
    private var displayed = 0
    private lazy var trial = FreshExperiment(operationPrompts: OperationPrompts { [weak self] window in
        guard !window.isVisible else { exit(80) }
        self?.displayed += 1
    })
    private lazy var delegate = AppDelegate(model: trial.model, termination: wait)
    private var started: TimeInterval?
    private var accepted = false

    static func run() -> Never {
        guard CommandLine.arguments.contains("--background-checks"),
              ProcessInfo.processInfo.environment["ORVLET_CHECK_STATE"] != nil else { exit(77) }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard !app.isActive, app.activationPolicy() == .prohibited else { exit(78) }
        let driver = BackgroundQuitCheck()
        app.delegate = driver
        let tokens = [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in exit(79) }
        }
        withExtendedLifetime((driver, tokens)) { app.run() }
        exit(81)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do {
                let model = trial.model
                let card = SideTask(kind: .web, title: "Untouched")
                model.sideTasks.append(card)
                model.commitTaskChanges()
                model.promptLibraryRename(card.id)
                try await GoalProtocolCheck.waitFor { self.displayed == 1 }
                model.requestAddress()
                await Task.yield()
                #if FERRILA_TRACELAB
                let traceLab = model.traceLab
                traceLab.directory = model.attachmentStore.directory.appendingPathComponent("Logs")
                traceLab.start(.standard)
                guard let request = traceLab.session?.send("Background fixture") else { exit(82) }
                request.ready(text: "Completed fixture")
                #endif
                if stalled { _ = wait.begin() }
                let menu = delegate.makeStatusMenu()
                menu.update()
                guard let index = menu.items.firstIndex(where: { $0.action == #selector(AppDelegate.quit) }),
                      menu.items[index].target === delegate, menu.items[index].isEnabled,
                      !NSApp.isActive, NSApp.modalWindow == nil, NSApp.windows.allSatisfy({ !$0.isVisible }) else { exit(83) }
                started = ProcessInfo.processInfo.systemUptime
                if system { NSApp.terminate(nil) }
                else { menu.performActionForItem(at: index) }
            } catch { exit(84) }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let decision = delegate.applicationShouldTerminate(sender)
        accepted = decision != .terminateCancel
        return decision
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard let started, accepted else { exit(85) }
        delegate.applicationWillTerminate(notification)
        let seconds = ProcessInfo.processInfo.systemUptime - started
        let model = trial.model
        guard seconds < 4, stalled ? seconds >= 1.8 : seconds < 1.8,
              model.operationPrompts.isClosing, displayed == 1, model.libraryMetadata.values.allSatisfy({ $0.name == nil }),
              !NSApp.isActive, NSApp.modalWindow == nil, NSApp.windows.allSatisfy({ !$0.isVisible }) else { exit(86) }
        #if FERRILA_TRACELAB
        guard !model.traceLab.finishing, let url = model.traceLab.lastChat,
              (try? String(contentsOf: url, encoding: .utf8))?.contains("Completed fixture") == true else { exit(87) }
        #endif
        trial.finish()
        let mode = (system ? "system-" : "") + (stalled ? "stalled" : "normal")
        FileHandle.standardOutput.write(Data("Verified menu quit \(mode) in \(seconds) seconds\n".utf8))
    }
}
#endif
