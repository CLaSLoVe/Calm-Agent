#if DEBUG
    import SwiftUI

    private final class HistoryDefaults: UserDefaults {
        var rejectWork = false
        override func set(_ value: Any?, forKey key: String) {
            if rejectWork && key == "work.v1" { return }
            super.set(value, forKey: key)
        }
    }

    @MainActor
    enum TaskHistoryCheck {
        static func background() async {
            var checks: [String] = []
            let report = URL(fileURLWithPath: "/tmp/orvlet-task-history-checks.json")
            do {
                try await checkHistoryPanel(&checks)
                try await clearDuringReading(&checks)
                try await recycleProjects(&checks)
                try await closeSharedProjects(&checks)
                try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                exit(0)
            } catch {
                try? JSONSerialization.data(withJSONObject: ["ok": false, "checks": checks, "error": error.localizedDescription]).write(to: report)
                exit(1)
            }
        }

        private static func clearDuringReading(_ checks: inout [String]) async throws {
            let trial = FreshExperiment(), model = trial.model
            let id = UUID(), message = model.appendMessage("Rewrite this", isUser:true, taskID:id)
            defer { model.readingRequests.completionCheck = nil; trial.finish() }
            var ended = false
            model.readingRequests.completionCheck = { _, paint in
                paint("First line")
                try? await Task.sleep(for:.seconds(1))
                ended = true
                return "Obsolete answer"
            }
            model.readingRequests.begin("Rewrite this",id:id,messageID:message,intent:.rewrite,input:.inline)
            try await GoalProtocolCheck.waitFor { model.sideTasks.first { $0.id == id }?.reading?.answer == "First line" }
            model.readingRequests.drafts[id] = "Keep this unsent draft"
            model.openTaskHistory()
            model.clearHistoryChats(model.historyChatSelection)
            try await GoalProtocolCheck.waitFor { ended }
            let card = model.sideTasks.first { $0.id == id }?.reading
            try StateMachineCheck.require(card?.phase == .stopped && card?.answer == "First line"
                && model.readingRequests.drafts[id] == "Keep this unsent draft"
                && model.messages.isEmpty && model.readingRequests.userActivities.isEmpty,
                "History stops the old reader, rejects late text and preserves its partial card and unsent draft", &checks)
        }

        private static func checkHistoryPanel(_ checks: inout [String]) async throws {
            let suite = "orvlet-history-panel-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = AppModel(defaults: defaults)
            model.settings.autoAdapt = false
            model.settings.allowAgents = false
            model.settings.reduceMotion = true
            model.settings.commandBarLanguage = .english
            model.settings.appearance = .light
            defer { model.taskClock?.invalidate(); model.taskRuntime.stopAll() }

            let tea = try model.startTimer(seconds: 600, title: "Tea")
            let item = SideTask(kind: .workspace, title: "壁上观")
            model.sideTasks.append(item)
            let request = UUID()
            model.appendMessage("播放《壁上观》。", isUser: true, taskID: item.id, requestID: request)
            model.appendMessage("正在播放《壁上观》。", isUser: false, taskID: item.id, requestID: request)
            model.reportTaskIssue(item.id, source: .browser, detail: "The background browser disconnected. Reload to reconnect.")
            model.reportTaskIssue(item.id, source: .interface, detail: "The data couldn’t be read because it isn’t in the correct format.")
            model.requestProgress[request] = ["Finding playback…", "Starting music…"]
            model.openTaskConversation(item.id)
            let focus = BackgroundFocusCheck()
            let panel = NSPanel(contentRect: NSRect(x: -18000, y: -18000, width: CommandBarLayout.width, height: model.commandWindowHeight),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: CommandWindowView(model: model))
            host.sizingOptions = []
            panel.contentView = host
            panel.orderBack(nil)
            defer { panel.orderOut(nil) }
            func settle() async throws {
                panel.setContentSize(NSSize(width: CommandBarLayout.width, height: model.commandWindowHeight))
                try await Task.sleep(for: .milliseconds(180))
                host.layoutSubtreeIfNeeded()
            }
            // Query the actual SwiftUI accessibility tree in our own background window.
            func displays(_ text: String, in node: NSObject, depth: Int = 0) -> Bool {
                guard depth < 32 else { return false }
                for name in ["accessibilityLabel","accessibilityValue","accessibilityTitle"] {
                    if node.responds(to:NSSelectorFromString(name)), let value = node.value(forKey:name) as? String,
                       value.contains(text) { return true }
                }
                guard node.responds(to:NSSelectorFromString("accessibilityChildren")),
                      let children = node.value(forKey:"accessibilityChildren") as? [NSObject] else { return false }
                return children.contains { displays(text,in:$0,depth:depth+1) }
            }
            func pressButton(_ id: String) async throws {
                let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
                guard let control = DebugHarness.accessibleElement(id, in: host),
                      control.responds(to: action) else { throw AppError.message("Missing history control " + id) }
                _ = control.perform(action)
                try await settle()
            }
            try await settle()
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-history-thread-light.png")
            model.settings.appearance = .dark
            try await settle()
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-history-thread-dark.png")
            try StateMachineCheck.require(model.taskHistoryItems.first { $0.id == item.id }?.preview == "正在播放《壁上观》。",
                "History previews the reply when later system issues arrive", &checks)
            try await pressButton("conversation-activity")
            try StateMachineCheck.require(displays("Finding playback",in:host),
                "The activity disclosure opens from the rendered conversation", &checks)
            try await pressButton("conversation-activity")
            // Keep real history persistence. Live-test mode disables it, so use
            // a temporary verified credential with the offline model response.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer { try? FileManager.default.removeItem(at: directory) }
            let credentials = LocalCredentials(directory: directory)
            let token = UUID().uuidString
            let connection = model.settings.mainConnection
            try credentials.save(token, account: connection.keyAccount)
            model.testCredentials = credentials
            model.verifiedModelKey = VerifiedModelKey(connection, key: token)
            model.commandUnderstandingCheck = { _ in #"{"action":"ask","message":"Which movement?","options":[{"title":"First movement","detail":"Use the first movement"}]}"# }
            model.command = "Play a movement"
            model.sendCommand()
            await model.dialogueJob?.value
            model.cancelDialogue()
            try await settle()
            try await SideScreenCheck.snapshot(panel, path:"/tmp/orvlet-history-question.png")
            let relaunch = AppModel(defaults:defaults)
            defer { relaunch.taskClock?.invalidate(); relaunch.taskRuntime.stopAll(); relaunch.browser.dispose() }
            relaunch.openTaskConversation(item.id)
            try StateMachineCheck.require(displays("Which movement?",in:host) && displays("Play a movement",in:host)
                && relaunch.visibleConversation.suffix(2).map(\.text) == ["Play a movement","Which movement?"]
                && relaunch.visibleConversation.suffix(2).map(\.isUser) == [true,false],
                "An unanswered clarification is visible in the normal transcript and reloads in order", &checks)
            defaults.set("ask",forKey:OperationReview.modeKey)
            try await pressButton("delete-history-tasks")
            try await pressButton("cancel-history-deletion")
            try StateMachineCheck.require(model.visibleConversation.count == 6, "Cancelling keeps the task and its full conversation", &checks)
            defaults.set("automatic",forKey:OperationReview.modeKey)
            try StateMachineCheck.require(model.trashReview([tea]).policy(defaults) == .ask &&
                model.trashReview([item.id,tea]).policy(defaults) == .ask &&
                model.trashReview(InstalledProject.ids).policy(defaults) == .ask,
                "Running tasks, mixed selections and permanent removals still require a decision", &checks)
            try await pressButton("delete-history-tasks")
            try StateMachineCheck.require(model.conversationTaskID == nil && model.taskHistoryItems.map(\.id) == [tea]
                && model.libraryDeletion == [item.id],
                "One click moves only the idle card and thread to recoverable Trash and returns to History", &checks)

            try await pressButton("open-task-trash")
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-trash-dark.png")
            try StateMachineCheck.require(displays("壁上观", in:host) && displays("Restore", in:host),
                "Trash displays the removed task and Restore in the history panel", &checks)
            try await pressButton("restore-" + item.id.uuidString)
            try StateMachineCheck.require(model.conversationTaskID == item.id && model.visibleConversation.count == 6
                && displays("Which movement?", in:host) && model.trashedTasks.isEmpty,
                "Restore opens the complete original transcript including the clarification", &checks)
            try await pressButton("delete-history-tasks")

            let artifact = model.work.view(tea)!.selected
            let other = UUID()
            _ = try model.presentWork([artifact], layout: .single, title: "Tea", destination: other)
            await model.deleteHistoryTasks([tea])
            try StateMachineCheck.require(model.listedTasks.map(\.id) == [other] && model.taskHistoryItems.map(\.id) == [other]
                && !model.restoreHistoryTask(tea) && model.timerEntries.first?.deadline != nil,
                "Deleting a timer's original view preserves the other view's live countdown", &checks)
            model.closeTask(other)
            var keep = SideTask(kind: .calendar, title: "Design review")
            keep.liveValues = ["location": "Studio 3"]
            model.sideTasks.append(keep)
            model.commitTaskChanges()
            model.appendMessage("Keep the time", isUser: true, taskID: other)
            model.appendMessage("Where is it?", isUser: true, taskID: keep.id)
            model.appendMessage("Studio 3", isUser: false, taskID: keep.id)
            model.appendMessage("A conversation without a card", isUser: true)
            model.openTaskHistory()
            model.conversationDrafts[keep.id] = "Unsent change"
            model.settings.appearance = .light
            try await settle()
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-history-task-list.png")
            try await pressButton("clear-history-chats")
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-clear-history-chats.png")
            try StateMachineCheck.require(displays("Clear all chats?", in: host) && displays("Cards", in: host),
                "The bulk confirmation names chats and explains that cards are kept", &checks)
            try await pressButton("cancel-history-deletion")
            try StateMachineCheck.require(model.messages.count == 4 && model.work.view(other)?.closed == true,
                "Cancelling chat deletion preserves the transcripts and the closed card", &checks)
            try await pressButton("clear-history-chats")
            let later = model.appendMessage("New since confirmation", isUser: true)
            try await pressButton("confirm-history-deletion")
            try StateMachineCheck.require(model.messages.map(\.id) == [later] && model.work.view(other)?.selected == artifact
                && model.conversationDrafts[keep.id] == "Unsent change",
                "Clearing only affects confirmed chats, keeping drafts and later conversations", &checks)
            try await pressButton("clear-history-chats")
            try await pressButton("confirm-history-deletion")
            let readback = AppModel(defaults: defaults)
            readback.loadSideTasks()
            defer { readback.taskClock?.invalidate(); readback.taskRuntime.stopAll() }
            try StateMachineCheck.require(Set(readback.taskHistoryItems.map(\.id)) == [keep.id, other]
                && readback.listedTasks.map(\.id) == [keep.id] && readback.listedTasks.first?.liveValues?["location"] == "Studio 3"
                && readback.work.view(other)?.closed == true && readback.work.view(other)?.selected == artifact
                && readback.work.artifact(artifact) != nil && readback.messages.isEmpty,
                "Cleared chats stay gone after restart while open and closed cards keep their data and identities", &checks)
            try StateMachineCheck.require(Set(readback.trashedTasks.map(\.id)) == [tea,item.id]
                && readback.work.snapshot.trash?[item.id]?.messages.count == 6,
                "Clearing history leaves existing Trash entries and their transcripts untouched", &checks)
            await model.deleteHistoryTasks([other])
            let copySuite = "orvlet-trash-shared-" + UUID().uuidString
            let copy = UserDefaults(suiteName:copySuite)!
            defer { copy.removePersistentDomain(forName:copySuite) }
            copy.set(defaults.data(forKey:"work.v1"),forKey:"work.v1")
            let shared = AppModel(defaults:copy)
            defer { shared.taskClock?.invalidate(); shared.taskRuntime.stopAll() }
            shared.restoreFromTrash(other)
            let opened = shared.restoreHistoryTask(other)
            try StateMachineCheck.require(opened && shared.work.view(tea)?.resourceOnly == true
                && !shared.taskHistoryItems.contains { $0.id == tea } && shared.work.view(other)?.selected == artifact
                && shared.sideTasks.first { $0.id == tea }?.deadline == nil,
                "Restoring a secondary native view keeps its owner in Trash without restarting the countdown", &checks)
            shared.restoreFromTrash(tea)
            try StateMachineCheck.require(shared.work.view(tea)?.selected == artifact && shared.work.view(tea)?.resourceOnly != true
                && shared.work.snapshot.artifacts.values.filter { $0.native?.id == tea }.map(\.id) == [artifact], "Restoring both views uses one native resource", &checks)
            try await pressButton("open-task-trash")
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-trash-light.png")
            try StateMachineCheck.require(displays("Tea (1)",in:host) && displays("Tea (2)",in:host),
                "Equal project names are distinct in the rendered Trash list", &checks)
            try await pressButton("purge-" + item.id.uuidString)
            try await pressButton("cancel-history-deletion")
            try StateMachineCheck.require(model.trashedTasks.count == 3, "Cancelling permanent deletion keeps every entry", &checks)
            try await pressButton("purge-" + item.id.uuidString)
            try await pressButton("confirm-history-deletion")
            try StateMachineCheck.require(model.trashedTasks.count == 2 && model.work.snapshot.trash?[item.id] == nil,
                "Confirmed permanent deletion removes only the selected item", &checks)
            try await pressButton("empty-task-trash")
            try await pressButton("confirm-history-deletion")
            try StateMachineCheck.require(model.trashedTasks.isEmpty && displays("Trash is empty",in:host)
                && model.work.snapshot.recycledResults?.isEmpty == true, "Empty Trash removes the last shared result", &checks)
            try await pressButton("back-to-history")
            let restored = AppModel(defaults: defaults)
            restored.loadSideTasks()
            defer { restored.taskClock?.invalidate(); restored.taskRuntime.stopAll() }
            var page = SideTask(kind: .web, title: "Reading list")
            page.sourceURL = "https://example.org/reading"
            restored.sideTasks.append(page)
            restored.commitTaskChanges()
            restored.sessions.put(SavedSession(url: page.sourceURL!, title: page.title, taskID: page.id))
            let goal = UUID(), attempt = UUID()
            restored.work.begin(goalID: goal, runID: attempt, request: "Summarize this reading")
            let intermediate = try restored.work.retain(title: "Notes", values: ["count": "2"], definition: WorkDefinition(),
                design: WorkDesign(), goalID: goal)
            restored.work.finish(goalID: goal, runID: attempt, status: .completed, taskID: page.id)
            let run = RequestRun(model: restored)
            restored.commandRuns.append(run)
            RequestRun.$current.withValue(run) {
                restored.beginAmbientRequest("Continue reading", taskID: page.id)
                run.job = Task {
                    try? await Task.sleep(for: .seconds(60))
                    restored.commandRuns.removeAll { $0 === run }
                    run.context = nil
                    run.job = nil
                }
            }
            await restored.deleteHistoryTasks([page.id])
            let resumed = AppModel(defaults: defaults)
            resumed.loadSideTasks()
            defer { resumed.taskClock?.invalidate(); resumed.taskRuntime.stopAll() }
            if let session = resumed.sessions.entries.first { resumed.restoreSessionOnLaunch(session) }
            try StateMachineCheck.require(run.stopping && resumed.work.artifact(intermediate) == nil
                && resumed.work.snapshot.goals[goal] == nil && resumed.work.snapshot.attempts[attempt] == nil
                && resumed.sessions.entries.isEmpty && resumed.taskHistoryItems.map(\.id) == [keep.id],
                "Deletion waits for the task's request to stop, clears its retained work and removes its resume point", &checks)
            defaults.set([keep.id.uuidString], forKey: "pendingTaskDeletion.v1")
            let interrupted = AppModel(defaults: defaults)
            interrupted.loadSideTasks()
            try StateMachineCheck.require(interrupted.listedTasks.isEmpty && interrupted.taskHistoryItems.isEmpty
                && defaults.object(forKey: "pendingTaskDeletion.v1") == nil,
                "An interrupted deletion finishes before saved cards load on launch", &checks)
            try StateMachineCheck.require(!focus.tookFocus, "History interactions leave desktop focus alone", &checks)
        }

        private static func closeSharedProjects(_ checks: inout [String]) async throws {
            let suite = "ferrila-close-shared-" + UUID().uuidString
            let defaults = HistoryDefaults(suiteName: suite)!
            let model = AppModel(defaults: defaults)
            model.settings.allowAgents = false
            model.settings.autoAdapt = false
            defer {
                model.taskRuntime.stopAll()
                model.taskClock?.invalidate()
                defaults.removePersistentDomain(forName: suite)
            }
            let id = UUID()
            let markup = CardMarkup(html: "<span data-bind='value'></span>",
                                    compactHTML: "<span data-bind='value'></span>", css: "")
            let sample = TaskSurface(title: "Exposure", markup: markup, fields: [], actions: [], state: [:],
                                     runtime: .init(sources: [.init(key: "value", kind: .elapsed, format: .seconds)]))
            try model.commitTaskSurface(sample, id: id, ticket: nil)
            guard let result = model.work.view(id)?.selected else { throw AppError.message("Missing exposure clock") }
            let other = try model.presentWork([result], layout: .single, title: "Darkroom", destination: UUID())[0]
            defaults.rejectWork = true
            model.closeTask(id)
            try StateMachineCheck.require(model.listedTasks.contains { $0.id == id }
                && model.taskRuntime.receipts[result] != nil && !model.archivedTaskHistory.contains { $0.id == id },
                "A failed close keeps the project open and its scheduler attached", &checks)
            defaults.rejectWork = false
            model.closeTask(id)
            try StateMachineCheck.require(model.work.view(id)?.closed == true && model.taskRuntime.receipts[result] != nil
                && model.listedTasks.contains { $0.id == other }, "Closing one view preserves the other view's live data", &checks)
            await model.deleteHistoryTasks([other])
            let frozen = model.work.artifact(result)?.values["value"]
            model.taskRuntime.tick(now: .now.addingTimeInterval(120))
            try StateMachineCheck.require(frozen != nil && model.taskRuntime.receipts[result] == nil
                && model.work.artifact(result)?.values["value"] == frozen,
                "Deleting the last open view releases the shared resource and preserves the closed project", &checks)
            model.restoreFromTrash(other, openConversation: false)
            let readback = AppModel(defaults: defaults)
            defer { readback.taskRuntime.stopAll(); readback.taskClock?.invalidate() }
            readback.loadSideTasks()
            try StateMachineCheck.require(readback.listedTasks.isEmpty && readback.restoreHistoryTask(other, showCard: false)
                && readback.work.artifact(result)?.runtimeState?.phase == .paused
                && readback.taskRuntime.receipts[result] == nil && readback.work.artifact(result)?.values["value"] == frozen,
                "Trash recovery, restart and reopen retain the sample without restarting the scheduler", &checks)
        }

        private static func recycleProjects(_ checks: inout [String]) async throws {
            let suite = "orvlet-trash-" + UUID().uuidString
            let defaults = HistoryDefaults(suiteName:suite)!
            defer { defaults.removePersistentDomain(forName:suite) }
            let model = AppModel(defaults:defaults)
            model.settings.allowAgents = false
            model.settings.autoAdapt = false
            defer { model.taskClock?.invalidate(); model.taskRuntime.stopAll() }
            let result = try model.work.retain(title:"Tide book", values:["level":"2"], definition:WorkDefinition(),
                design:WorkDesign(), goalID:nil)
            let first = try model.presentWork([result],layout:.single,title:"Tide book")[0]
            let second = try model.presentWork([result],layout:.single,title:"Harbor",destination:UUID())[0]
            let message = model.appendMessage("Low water",isUser:true,taskID:first)
            try model.storeAttachments([.clipboardText("tide notes")], to:first)
            guard let attachment = model.attachments(for:first).first else { throw AppError.message("Attachment missing") }
            let url = try model.attachmentURL(attachment)
            defaults.rejectWork = true
            await model.deleteHistoryTasks([first])
            try StateMachineCheck.require(model.work.view(first) != nil && model.trashedTasks.isEmpty
                && model.messages.contains { $0.id == message } && model.attachments(for:first) == [attachment],
                "Rejected trash writes keep the live project, transcript and attachment", &checks)
            defaults.rejectWork = false
            await model.deleteHistoryTasks([first])
            var snapshot = CommandSnapshot(model,owner:nil,forced:false)
            snapshot.includeSavedProjects(model)
            try StateMachineCheck.require(!snapshot.targets.values.contains { $0.id == first }
                && snapshot.targets.values.contains { $0.id == second } && model.attachments(for:first).isEmpty,
                "Saved project candidates exclude the trashed view and retain its sibling", &checks)
            let prior = model.work.artifact(result)!
            _ = model.work.update(result,expecting:prior.revision) { $0.values["level"] = "5" }
            await model.deleteHistoryTasks([second])
            let reload = AppModel(defaults:defaults)
            reload.loadSideTasks()
            defer { reload.taskClock?.invalidate(); reload.taskRuntime.stopAll() }
            defaults.rejectWork = true
            reload.restoreFromTrash(first)
            try StateMachineCheck.require(reload.work.view(first) == nil && reload.trashedTasks.count == 2 && reload.messages.isEmpty,
                "A failed restore does not consume the recoverable copy or expose its conversation", &checks)
            defaults.rejectWork = false
            reload.restoreFromTrash(first)
            let content = try String(contentsOf:url,encoding:.utf8)
            try StateMachineCheck.require(reload.visibleConversation.map(\.id) == [message]
                && reload.attachments(for:first) == [attachment] && content == "tide notes"
                && reload.restoreHistoryTask(first) && reload.selectedSideTask?.id == first
                && reload.work.artifact(result)?.values["level"] == "5",
                "Reload and restore preserve identity, the latest shared edits, conversation and actual attachment bytes", &checks)
            let reopened = AppModel(defaults:defaults)
            reopened.loadSideTasks()
            defer { reopened.taskClock?.invalidate(); reopened.taskRuntime.stopAll() }
            try StateMachineCheck.require(reopened.work.view(first)?.selected == result && reopened.messages.map(\.id) == [message]
                && reopened.trashedTasks.map(\.id) == [second], "The restored project and transcript survive another launch", &checks)
            reload.permanentlyDelete([second:reload.trashedTasks[0].date])
            try StateMachineCheck.require(reload.work.artifact(result) != nil && reload.trashedTasks.isEmpty,
                "Purging a sibling cannot destroy the restored project", &checks)
            await reload.deleteHistoryTasks([first])
            let oldDate = reload.trashedTasks[0].date
            reload.restoreFromTrash(first)
            await reload.deleteHistoryTasks([first])
            reload.permanentlyDelete([first:oldDate])
            try StateMachineCheck.require(reload.trashedTasks.count == 1 && FileManager.default.fileExists(atPath:url.path),
                "An old confirmation cannot purge a newly trashed generation", &checks)
            try StateMachineCheck.require(reload.clearChatMessages() && reload.trashedTasks.first?.messages.isEmpty == true,
                "Clearing chat data also removes archived conversations without deleting the saved project", &checks)
            try reload.work.purgeTrash([first:reload.trashedTasks[0].date],attachments:[attachment])
            let final = AppModel(defaults:defaults)
            final.loadSideTasks()
            defer { final.taskClock?.invalidate(); final.taskRuntime.stopAll() }
            try StateMachineCheck.require(final.trashedTasks.isEmpty && final.work.artifact(result) == nil
                && final.messages.isEmpty && !FileManager.default.fileExists(atPath:url.path),
                "Permanent deletion survives relaunch and deletes the owned attachment", &checks)
        }

        static func run(_ model: AppModel, delegate: AppDelegate) async {
            model.isLiveTest = true
            model.persistHistory = false
            model.settings.autoAdapt = false
            model.settings.appearance = .light
            model.settings.reduceMotion = true
            model.archivedTaskHistory = []
            model.sideTasks = []
            model.messages = []
            var checks: [String] = []
            func check(_ condition: Bool, _ text: String) throws {
                guard condition else { throw AppError.message(text) }
                checks.append(text)
            }
            func settle() async throws {
                delegate.resizeCommandPanel()
                delegate.commandPanel?.resignKey()
                try await Task.sleep(for: .milliseconds(400))
            }
            let suite = "orvlet-history-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            do {
                let clock = SideTask(kind: .workspace, title: "Beijing clock")
                let music = SideTask(kind: .workspace, title: "Dream Funk")
                model.sideTasks = [clock, music]
                model.appendMessage("给个北京时间时钟", isUser: true, taskID: clock.id)
                model.appendMessage("北京时间正在持续更新。", isUser: false, taskID: clock.id)
                model.appendMessage("播放 dream funk", isUser: true, taskID: music.id)
                model.appendMessage("音乐已开始播放。", isUser: false, taskID: music.id)
                model.openTaskHistory()
                try await settle()
                try check(
                    model.visibleConversation.isEmpty && model.taskHistoryItems.count == 2,
                    "History opens a task index without interleaving messages")
                guard let panel = delegate.commandPanel else { throw AppError.message("History window missing") }
                try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-task-history-index.png")
                model.openTaskConversation(clock.id)
                model.command = "保留秒数"
                try await settle()
                try check(
                    model.visibleConversation.count == 2
                        && model.visibleConversation.allSatisfy { $0.taskID == clock.id },
                    "Opening a card shows only its own conversation")
                model.selectTask(music.id, expanded: false)
                try check(
                    model.conversationTaskID == clock.id,
                    "Selecting another card does not retarget the open conversation")
                model.openTaskConversation(music.id)
                model.command = "换一首"
                model.openTaskConversation(clock.id)
                try await settle()
                try check(model.command == "保留秒数", "Drafts remain with their own tasks")
                model.command = ""
                try await settle()
                try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-task-history-conversation.png")
                model.settings.appearance = .dark
                try await settle()
                try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-task-history-dark.png")
                model.settings.appearance = .light
                model.openTaskConversation(music.id)
                model.beginAmbientRequest("改成24小时制", taskID: clock.id)
                model.deliverReply("时钟已改成24小时制。")
                try check(
                    model.messages.last?.taskID == clock.id
                        && model.visibleConversation.allSatisfy { $0.taskID == music.id }
                        && model.feedback?.taskID == clock.id,
                    "A background reply keeps its owner while another conversation is open")
                model.finishAmbientRequest()
                model.dismissFeedback()
                model.collapse()
                model.openTaskHistory()
                try check(
                    model.taskHistoryItems.first(where: { $0.id == clock.id })?.state == "Open",
                    "Folding keeps the card open in task history")
                model.closeTask(clock.id)
                try check(
                    model.taskHistoryItems.first(where: { $0.id == clock.id })?.state == "Closed"
                        && model.messages.contains { $0.taskID == clock.id },
                    "Closing a card keeps its conversation and restorable state")
                defaults.set(try JSONEncoder().encode(model.archivedTaskHistory), forKey: "taskHistory.v1")
                defaults.set(try JSONEncoder().encode(model.messages), forKey: "conversation.v1")
                let restored = AppModel(defaults: defaults)
                restored.settings.autoAdapt = false
                restored.openTaskConversation(clock.id)
                try check(
                    restored.visibleConversation.count == 3 && restored.restoreHistoryTask(clock.id, showCard: false),
                    "A new model instance restores a closed task and its own conversation")
                restored.command = "Discard this task's draft"
                await restored.deleteHistoryTasks([clock.id])
                try check(
                    restored.conversationDrafts[clock.id] == nil, "Deleting the open task also discards its draft")
                let reread = AppModel(defaults: defaults)
                try check(
                    !reread.taskHistoryItems.contains { $0.id == clock.id }
                        && reread.messages.contains { $0.taskID == music.id },
                    "Deleting one task's history persists and leaves other conversations intact")
                let unbound = ChatMessage(text: "Unowned", isUser: true)
                let bound = ChatMessage(taskID: music.id, text: "Music", isUser: true)
                defaults.set(try JSONEncoder().encode([unbound, bound]), forKey: "conversation.v1")
                let reloaded = AppModel(defaults: defaults)
                try check(reloaded.messages.map(\.id) == [bound.id],
                    "Restoration never invents ownership for an unattributed message")
                model.busy = true
                let musicRun = RequestRun(model: model)
                model.commandRuns.append(musicRun)
                model.beginAmbientRequest("Background music", taskID: music.id)
                model.agent.interpretationOverride = { _ in RequestIntent(kind: .general) }
                var independentID: UUID?
                model.agent.completionOverride = { _ in
                    independentID = model.requestCardID
                    return ["tool_calls": [RequestStep(tool: "finish", arguments: JSONText.encode(["outcome": "answer", "reply": "Independent task"])).call]]
                }
                model.selectChat(true)
                model.command = "Create an independent calculator"
                model.sendCommand()
                for _ in 0..<100 where independentID == nil || model.commandRuns.count > 1 {
                    try await Task.sleep(for: .milliseconds(30))
                }
                try check(independentID != nil && independentID != music.id && musicRun.context?.owner?.id == music.id
                    && model.queuedTaskRequests.isEmpty, "An independent task runs without steering the conversation already open")
                model.agent.interpretationOverride = nil
                model.agent.completionOverride = nil
                model.busy = false
                model.finishAmbientRequest()
                model.commandRuns.removeAll { $0 === musicRun }
                let requestID = UUID()
                let failedID = UUID()
                let failedMessage = model.appendMessage("A request that fails", isUser: true, taskID: failedID)
                model.beginAmbientRequest("A request that fails", messageID: failedMessage)
                model.failAmbientRequest("Source unavailable")
                model.deliverReply("Source unavailable", kind: .failure)
                try check(
                    model.messages.last?.taskID == failedID && model.messages.last?.text == "Source unavailable"
                        && model.feedback?.taskID != failedID && !model.reminders.contains { $0.owner == failedID },
                    "A failed preparation keeps the request, error and card in one conversation")
                model.finishAmbientRequest()
                model.dismissFeedback()
                model.openTaskConversation(failedID)
                model.beginAmbientRequest("Retry the same task", taskID: failedID)
                model.adoptRequestTask(.workspace(requestID))
                try check(
                    model.conversationTaskID == requestID && model.messages.filter { $0.taskID == requestID }.count == 2
                        && !model.taskHistoryItems.contains { $0.id == failedID },
                    "Resolving a retried task transfers its entire conversation without leaving an orphan history entry"
                )
                model.finishAmbientRequest()
                let retainedID = UUID()
                let noisyID = UUID()
                model.messages =
                    [ChatMessage(taskID: retainedID, text: "Keep this other task", isUser: true)]
                    + (0..<510).map { ChatMessage(taskID: noisyID, text: "Message \($0)", isUser: true) }
                model.appendMessage("Newest", isUser: false, taskID: noisyID)
                try check(
                    model.messages.contains { $0.taskID == retainedID }
                        && model.messages.filter { $0.taskID == noisyID }.count == 500,
                    "One busy conversation cannot evict another task's history")
                model.messages = [
                    ChatMessage(taskID: music.id, text: "播放 dream funk", isUser: true),
                    ChatMessage(taskID: music.id, text: "音乐已开始播放。", isUser: false),
                    ChatMessage(taskID: clock.id, text: "给个北京时间时钟", isUser: true),
                ]
                model.openTaskHistory()
                try await settle()
                try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-task-history-closed.png")
                let runtimeID = UUID()
                let surface = TaskSurface(
                    title: "Elapsed",
                    markup: CardMarkup(
                        html: "<span data-bind='elapsed'></span>", compactHTML: "<span data-bind='elapsed'></span>",
                        css: ""), fields: [], actions: [], state: [:],
                    runtime: TaskRuntimeSpec(sources: [TaskDataSource(key: "elapsed", kind: .elapsed, format: .seconds)]
                    ))
                model.publishTaskSurface(try surface.validated(), id: runtimeID)
                try await model.taskRuntime.verify(model.work.view(runtimeID)?.selected ?? runtimeID)
                model.closeTask(runtimeID)
                try check(model.restoreHistoryTask(runtimeID), "A closed running tool can be restored from History")
                let source = model.work.view(runtimeID)?.selected ?? runtimeID
                try check(model.taskRuntime.receipts[source] == nil &&
                    model.sideTasks.first(where: { $0.id == runtimeID })?.runtimeState?.phase == .paused,
                    "Opening a saved tool leaves its data engine paused")
                try check(model.taskRuntime.control(source, operation: "resume"), "Explicit resume restarts the saved tool")
                try await model.taskRuntime.verify(source)
                model.openTaskConversation(runtimeID)
                model.selectedTaskID = music.id
                model.agent.completionOverride = { _ in
                    ["tool_calls": [RequestStep(tool: "control_task", arguments: JSONText.encode(["operation": "pause", "complete": true])).call]]
                }
                model.command = "暂停"
                model.sendCommand()
                for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(25)) }
                try check(
                    model.sideTasks.first(where: { $0.id == runtimeID })?.runtimeState?.phase == .paused
                        && model.messages.last?.taskID == runtimeID,
                    "A local control in a task conversation targets that task even when another card is selected")
                model.closeTask(runtimeID)
                _ = model.restoreHistoryTask(runtimeID)
                try check(
                    model.sideTasks.first(where: { $0.id == runtimeID })?.runtimeState?.phase == .paused,
                    "A tool paused before closing stays paused when restored")
                model.closeTask(runtimeID)
                model.openTaskConversation(runtimeID)
                model.agent.completionOverride = { _ in
                    ["tool_calls": [RequestStep(tool: "control_task", arguments: JSONText.encode(["operation": "resume", "complete": true])).call]]
                }
                model.command = "继续"
                model.sendCommand()
                for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(25)) }
                try check(
                    model.sideTasks.first(where: { $0.id == runtimeID })?.runtimeState?.phase == .running
                        && model.visibleConversation.contains { $0.text == "暂停" }
                        && model.visibleConversation.last(where: { $0.isUser })?.text == "继续",
                    "Continuing a removed task restores it from history with its messages and local controls intact")
                let result: [String: Any] = ["ok": true, "checks": checks]
                try JSONSerialization.data(withJSONObject: result, options: .prettyPrinted).write(
                    to: URL(fileURLWithPath: "/tmp/orvlet-task-history-checks.json"))
                model.taskRuntime.stopAll()
                if CommandLine.arguments.contains("--keep-open") {
                    model.selectChat(false)
                    model.pinned = true
                    model.taskShelfVisible = true
                    model.onShow?()
                    return
                }
                exit(0)
            } catch {
                try? JSONSerialization.data(
                    withJSONObject: ["ok": false, "checks": checks, "error": error.localizedDescription],
                    options: .prettyPrinted
                ).write(to: URL(fileURLWithPath: "/tmp/orvlet-task-history-checks.json"))
                exit(1)
            }
        }
    }
#endif
