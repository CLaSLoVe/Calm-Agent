#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum TaskDismissalCheck {
    static func commandDrag(in folder: URL) async throws -> [String] {
        var checks: [String] = []
        func check(_ value: Bool, _ name: String) throws {
            try StateMachineCheck.require(value, name, &checks)
        }
        let suite = "orvlet.command-drag." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.autoAdapt = false
        model.settings.reduceMotion = true
        model.settings.commandBarLanguage = .english
        model.settings.compactLayout = .vertical
        let tea = try model.startTimer(seconds: 300, title: "Tea")
        let focus = try model.startTimer(seconds: 300, title: "Focus")
        let calendar = SideTask(kind: .calendar, title: "Design review")
        model.sideTasks.append(calendar)
        let focusCheck = BackgroundFocusCheck()
        let panel = ShellPanel(contentRect: NSRect(origin: NSPoint(x: -16000, y: -16000), size: model.fullCompactSize),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        if NSApp.activationPolicy() == .prohibited {
            try check(!panel.canBecomeKey, "Background drags cannot take keyboard focus")
        }
        let host = NSHostingView(rootView: AnyView(CalmStrip(model: model)))
        panel.contentView = host
        panel.orderBack(nil)
        defer {
            panel.orderOut(nil)
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
        }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()
        }
        func target(_ id: UUID) throws -> WindowDragArea.DragView {
            func find(_ view: NSView) -> WindowDragArea.DragView? {
                if let drag = view as? WindowDragArea.DragView, drag.identifier?.rawValue == id.uuidString,
                   drag.onOutsideDrop != nil, drag.bounds.width > 45 { return drag }
                return view.subviews.lazy.compactMap { find($0) }.first
            }
            guard let drag = find(host) else { throw AppError.message("Missing rendered drag handle") }
            return drag
        }
        func send(_ type: NSEvent.EventType, _ point: NSPoint, _ flags: NSEvent.ModifierFlags = []) {
            panel.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
        func key(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
            panel.sendEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
        }
        try await settle()
        guard let tool = model.timerTool, let owner = model.primaryTimerEntry?.id else { throw AppError.message("Missing timer") }
        let appearance = model.dragAppearance(tool.id)
        try check(appearance.closeLabel == "Release to close" && appearance.detachLabel == "Release to open in window"
                  && model.deleteTaskLabel == "Move to Trash", "Close and detach previews are distinct from explicit deletion")
        let timer = try target(tool.id)
        let origin = timer.convert(NSPoint(x: timer.bounds.midX, y: timer.bounds.midY), to: nil)
        let outside = NSPoint(x: panel.frame.width + 90, y: origin.y)
        let trashKeys: NSEvent.ModifierFlags = [.command, .shift]
        send(.leftMouseDown, origin, .command)
        send(.leftMouseDragged, outside, .command)
        try await settle()
        guard let preview = timer.dragPreviewPanel else { throw AppError.message("Missing close preview") }
        try check(timer.closeArmed && model.sideTasks.contains { $0.id == owner }, "Command previews closing before release")
        try await SideScreenCheck.snapshot(preview, path: folder.appendingPathComponent("close.png").path)
        key(.flagsChanged, 55)
        try check(!timer.closeArmed && timer.outsideDropArmed, "Releasing Command restores window preview in place")
        key(.flagsChanged, 55, .command)
        try check(timer.closeArmed, "Pressing Command changes the preview without moving")
        key(.flagsChanged, 56, trashKeys)
        try await settle()
        try check(timer.outsideDropArmed && !timer.closeArmed && model.pendingCardTrash.isEmpty,
                  "Adding Shift changes the close preview without starting deletion")
        try await SideScreenCheck.snapshot(preview, path: folder.appendingPathComponent("trash.png").path)
        send(.leftMouseDragged, origin, trashKeys)
        send(.leftMouseUp, origin, trashKeys)
        try await settle()
        try check(!timer.closeArmed && model.pendingCardTrash.isEmpty && model.timerTool?.hidden == false
            && model.sideTasks.contains { $0.id == owner }, "Returning to the capsule cancels trash")
        send(.leftMouseDown, origin)
        send(.leftMouseDragged, outside, trashKeys)
        key(.keyDown, 53)
        send(.leftMouseUp, outside, trashKeys)
        try await settle()
        try check(model.draggingTaskID == nil && model.pendingCardTrash.isEmpty && model.timerTool?.hidden == false
            && model.sideTasks.contains { $0.id == owner }, "Escape cancels Command-Shift drag")
        send(.leftMouseDown, origin, trashKeys)
        send(.leftMouseDragged, outside, trashKeys)
        key(.flagsChanged, 56, .command)
        try check(timer.closeArmed, "Releasing Shift switches back to close")
        send(.leftMouseUp, outside, .command)
        try await settle()
        try check(model.timerEntries.isEmpty && model.visibleTasks.contains { $0.id == calendar.id }
            && [tea, focus].allSatisfy { id in model.libraryItems.contains { $0.id == id && !$0.isOpen } },
            "Command drag closes the timer group and leaves the unrelated card open")
        model.openLibraryCard(tea, inCapsule: true)
        try check(model.timerEntries.count == 1 && model.timerEntries.first?.id == tea
            && model.timerEntries.first?.deadline == nil && (model.timerEntries.first?.remaining ?? 0) > 0,
            "Opening one saved timer restores its progress without restarting either countdown")
        let artifact = try model.work.retain(title: "Loom", values: ["pattern": "twill"],
            definition: WorkDefinition(), design: WorkDesign(), goalID: nil)
        let project = try model.presentWork([artifact], layout: .single, title: "Loom")[0]
        let message = model.appendMessage("Keep this pattern", isUser: true, taskID: project)
        panel.setContentSize(model.fullCompactSize)
        try await settle()
        for closing in [false, true] {
            let row = try target(project)
            let start = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
            let end = NSPoint(x: panel.frame.width + 90, y: start.y)
            send(.leftMouseDown, start)
            send(.leftMouseDragged, end, .command)
            send(.leftMouseUp, end, closing ? .command : [])
            try await settle()
            if closing {
                try check(!model.listedTasks.contains { $0.id == project }
                    && model.messages.contains { $0.id == message && $0.taskID == project }
                    && model.libraryItems.contains { $0.id == project && !$0.isOpen },
                    "Command drag preserves the project and its conversation")
            } else {
                guard let window = model.floatingWindows.panel(for: project) else { throw AppError.message("Missing detached window") }
                let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13)!
                _ = window.performKeyEquivalent(with: key)
                try check(window.isVisible && model.detachedIDs.contains(project), "Ordinary drop detaches and Command-W leaves the card alone")
                model.returnToCapsule(project)
                try await settle()
            }
        }
        let restored = AppModel(defaults: defaults)
        restored.isLiveTest = true
        restored.loadSideTasks()
        defer { restored.taskClock?.invalidate(); restored.taskRuntime.stopAll() }
        try check(restored.work.view(project)?.closed == true && restored.work.view(project)?.selected == artifact
            && restored.work.artifact(artifact)?.values["pattern"] == "twill"
            && !restored.ambientTasks.contains { $0.id == project }, "Reload retains the closed project and its data")
        restored.openLibraryCard(project, inCapsule: true)
        try check(restored.visibleTasks.contains { $0.id == project }, "Opening a saved task preserves its identity")
        model.openLibraryCard(project, inCapsule: true)
        panel.setContentSize(model.fullCompactSize)
        try await settle()
        func commandShiftDrop() throws -> Bool {
            let row = try target(project)
            let start = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
            let end = NSPoint(x: panel.frame.width + 90, y: start.y)
            send(.leftMouseDown, start, trashKeys)
            send(.leftMouseDragged, end, trashKeys)
            let closing = row.closeArmed
            send(.leftMouseUp, end, trashKeys)
            return closing
        }
        model.favoriteLibraryCards([project], true)
        try await settle()
        let closing = try commandShiftDrop()
        try await settle()
        try check(closing && model.pendingCardTrash.isEmpty && model.isFavoriteCard(project)
            && model.work.view(project)?.closed == true && model.work.artifact(artifact)?.values["pattern"] == "twill"
            && model.messages.contains { $0.id == message && $0.taskID == project },
            "Command-Shift drag previews close and preserves the locked card, data and chat")
        model.openLibraryCard(project, inCapsule: true)
        model.favoriteLibraryCards([project], false)
        try await settle()
        let closingUnlocked = try commandShiftDrop()
        try check(!closingUnlocked, "Unprotected drag still previews trash")
        guard let pending = model.pendingCardTrash[project] else { throw AppError.message("Missing drag undo countdown") }
        try check(pending.owner == project && (2.8...3.0).contains(pending.deadline?.timeIntervalSinceNow ?? 0)
            && model.work.view(project)?.closed != true, "Command-Shift drop gives the original card three seconds to undo")
        try await settle()
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard let undo = DebugHarness.accessibleElement("capsule-trash-undo-" + project.uuidString, in: host),
              undo.responds(to: press) else { throw AppError.message("Missing drag undo button") }
        _ = undo.perform(press)
        try await settle()
        try check(model.pendingCardTrash.isEmpty && model.visibleTasks.contains { $0.id == project }
            && model.work.artifact(artifact)?.values["pattern"] == "twill" && model.messages.contains { $0.id == message },
            "Undo on the rendered row keeps the same open card, data and conversation")
        _ = try commandShiftDrop()
        try await Task.sleep(for: .milliseconds(2700))
        try check(model.pendingCardTrash[project] != nil && model.work.view(project) != nil,
                  "The cancelled countdown cannot delete the card on a second drag")
        try await Task.sleep(for: .milliseconds(600))
        try check(model.pendingCardTrash.isEmpty && model.work.view(project) == nil
            && model.trashedTasks.first { $0.id == project }?.messages.first?.id == message
            && model.visibleTasks.contains { $0.id == calendar.id }, "Only the dropped card enters Trash on expiry")
        model.restoreFromTrash(project, openConversation: false)
        try check(model.work.view(project)?.selected == artifact && model.work.artifact(artifact)?.values["pattern"] == "twill"
            && model.messages.contains { $0.id == message }, "Restoring a dragged card recovers its identity, data and chat")
        model.deletePresentedTask(project)
        try await settle()
        try check(model.work.view(project) == nil && model.work.artifact(artifact) == nil
            && !model.messages.contains { $0.id == message }
            && model.trashedTasks.first { $0.id == project }?.messages.first?.id == message,
            "Explicit removal moves the project and conversation to Trash")

        model.settings.capsuleMode = .edge
        model.edgeParking = EdgeParking(edge: .right)
        model.edgeRevealed = true
        panel.setContentSize(model.edgeStrip.size)
        host.rootView = AnyView(EdgeStrip(model: model, layout: model.edgeStrip))
        try await settle()
        let row = try target(calendar.id)
        let start = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        let short = NSPoint(x: start.x - 36, y: start.y)
        send(.leftMouseDown, start)
        send(.leftMouseDragged, short)
        key(.flagsChanged, 56, trashKeys)
        try await settle()
        guard let hint = row.dragPreviewPanel else { throw AppError.message("Missing edge drag preview") }
        try check(!row.outsideDropArmed, "A short pull cannot trash a docked card")
        try await SideScreenCheck.snapshot(hint, path: folder.appendingPathComponent("edge-short.png").path)
        send(.leftMouseDragged, NSPoint(x: -65, y: start.y))
        key(.flagsChanged, 55, .command)
        try check(row.closeArmed, "Command changes the stationary edge preview to close")
        key(.flagsChanged, 56, trashKeys)
        try await settle()
        try check(row.outsideDropArmed && !row.closeArmed && hint.isVisible && model.pendingCardTrash.isEmpty,
                  "Adding Shift keeps the trash preview active without moving the pointer")
        try await SideScreenCheck.snapshot(hint, path: folder.appendingPathComponent("edge-trash.png").path)
        send(.leftMouseUp, start, trashKeys)
        try await settle()
        try check(row.dragPreviewPanel == nil && model.pendingCardTrash.isEmpty && model.detachedIDs.isEmpty,
                  "Releasing back inside uses the actual release point and cancels trash")

        // A busy card used to reach an application-modal alert after the last
        // second, leaving its visible Undo inert and disabling even Quit.
        var player = SideTask(kind: .web, title: "Evening broadcast")
        player.listening = true
        player.hasMedia = true
        player.playing = true
        model.sideTasks.append(player)
        model.commitTaskChanges()
        model.settings.compactTaskLimit = 6
        let playerID = player.id
        let timerID = try model.startTimer(seconds: 90, title: "Glaze")
        guard let anchor = model.timerTool?.id else { throw PipelineFailure.presentation }
        model.outsideDropHandler(for: anchor)(.trash, .zero)
        CardCommands(model: model, id: playerID).delete.perform()
        panel.setContentSize(model.edgeStrip.size)
        host.rootView = AnyView(EdgeStrip(model: model, layout: model.edgeStrip))
        try await settle()
        func pressTrash(_ action: String, _ id: UUID) throws {
            guard let button = DebugHarness.accessibleElement("capsule-trash-" + action + "-" + id.uuidString, in: host),
                  button.responds(to: press) else { throw AppError.message("Missing trash control " + action) }
            _ = button.perform(press)
        }
        guard let original = model.pendingCardTrash[playerID], let grouped = model.pendingCardTrash[anchor] else {
            throw AppError.message("Missing active card confirmation")
        }
        try check(grouped.owner == timerID && grouped.title == "Glaze" &&
                  DebugHarness.accessibleElement("capsule-trash-confirm-" + anchor.uuidString, in: host) != nil,
                  "A grouped row names the actual timer and immediately offers an explicit decision")
        try await Task.sleep(for: .milliseconds(3100))
        try check(NSApp.modalWindow == nil && model.pendingCardTrash[playerID] == original &&
                  model.pendingCardTrash[anchor] == grouped && model.work.snapshot.trash?[timerID] == nil,
                  "Two independent approvals outlast Undo without a modal session or an automatic deletion")
        try await SideScreenCheck.snapshot(panel, path: folder.appendingPathComponent("edge-review.png").path)
        try pressTrash("undo", playerID)
        try await settle()
        try check(model.pendingCardTrash[playerID] == nil && model.sideTasks.contains { $0.id == playerID && $0.playing },
                  "Cancel still works after three seconds and leaves playback alone")
        model.timerAction(timerID, action: "toggle")
        model.confirmCardTrash(anchor, request: grouped)
        try await settle()
        try check(model.pendingCardTrash[anchor] == nil && model.timerEntries.contains { $0.id == timerID } &&
                  model.timerEntries.contains { $0.id == tea }, "A changed timer cannot authorize deletion of its replacement")
        CardCommands(model: model, id: playerID).delete.perform()
        model.confirmCardTrash(playerID, request: original)
        try await settle()
        guard let current = model.pendingCardTrash[playerID], current.requestID != original.requestID else {
            throw AppError.message("A stale confirmation acted on the new request")
        }
        try pressTrash("confirm", playerID)
        model.confirmCardTrash(playerID, request: current)
        try await settle()
        try check(model.pendingCardTrash.isEmpty && model.trashedTasks.filter { $0.id == playerID }.count == 1 &&
                  !model.sideTasks.contains { $0.id == playerID } && model.work.snapshot.trash?[calendar.id] == nil,
                  "A repeated confirmation removes the chosen card once and preserves other tasks")
        model.restoreLibraryCards([playerID])
        try check(model.libraryItems.contains { $0.id == playerID && !$0.trashed && !$0.isOpen } &&
                  !model.sideTasks.contains { $0.id == playerID && $0.playing },
                  "The original item is recoverable without restarting playback")
        defaults.set("ask", forKey: OperationReview.modeKey)
        CardCommands(model: model, id: calendar.id).delete.perform()
        guard let manual = model.pendingCardTrash[calendar.id], case .confirm(false, _) = manual.phase else {
            throw AppError.message("Always Ask skipped approval for an idle card")
        }
        defaults.set(UUID().uuidString, forKey: OperationReview.epochKey)
        model.confirmCardTrash(calendar.id, request: manual)
        try await settle()
        try check(model.pendingCardTrash.isEmpty && model.visibleTasks.contains { $0.id == calendar.id },
                  "A changed permission invalidates a pending decision")
        if NSApp.activationPolicy() == .prohibited {
            try check(!focusCheck.tookFocus && !panel.isKeyWindow && !NSApp.isActive,
                      "Dragging, cancelling, deleting and restoring cards leave the foreground app alone")
        }
        return checks
    }

    static func run() async throws {
        let suite = "orvlet.dismissal.check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.allowAgents = false
        model.settings.autoAdapt = false
        model.settings.appearance = .light
        let window = NSWindow(contentRect: NSRect(x: -16000, y: -16000, width: 320, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: AnyView(CalmStrip(model: model)
            .background(Color(red: 0.96, green: 0.955, blue: 0.98))))
        window.contentView = host
        window.orderBack(nil)
        defer {
            model.taskClock?.invalidate()
            window.orderOut(nil)
            defaults.removePersistentDomain(forName: suite)
        }
        func check(_ value: Bool, _ name: String) throws {
            guard value else { throw AppError.message(name) }
            print("PASS " + name)
        }
        func settle() async throws { try await Task.sleep(for: .milliseconds(500)) }
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        func click(_ point: NSPoint) {
            window.sendEvent(event(.leftMouseDown, point))
            window.sendEvent(event(.leftMouseUp, point))
        }
        let tea = try model.startTimer(seconds: 300, title: "Tea")
        let calendar = SideTask(kind: .calendar, title: "Design review")
        model.sideTasks.append(calendar)
        let meeting = calendar.id
        let artifact = try model.work.retain(title: "Parcel", values: ["delivery": "In transit"],
            definition: WorkDefinition(), design: WorkDesign(), goalID: nil)
        let parcel = try model.presentWork([artifact], layout: .single, title: "Parcel")[0]
        model.activeRequest = nil
        model.taskOrder = [meeting, tea, parcel]
        for layout in [CompactLayout.vertical, .horizontal] {
            model.setCompactLayout(layout)
            host.rootView = AnyView(CalmStrip(model: model))
            window.setContentSize(model.fullCompactSize)
            try await settle()
            let origin = window.frame.origin
            let handles = compactTargets(host)
            guard let source = handles.first(where: {
                $0.identifier?.rawValue == tea.uuidString && (layout == .vertical ? $0.bounds.width < 30 : $0.bounds.width > 50)
            }), let destination = handles.first(where: {
                $0.identifier?.rawValue == meeting.uuidString && $0.bounds.width > 50
            }) else { throw AppError.message("Missing rendered compact reorder controls") }
            let from = source.convert(NSPoint(x: source.bounds.midX, y: source.bounds.midY), to: nil)
            let to = destination.convert(NSPoint(x: destination.bounds.midX, y: destination.bounds.midY), to: nil)
            let deadline = model.primaryTimerEntry?.deadline
            window.sendEvent(event(.leftMouseDown, from))
            window.sendEvent(event(.leftMouseDragged, to))
            window.sendEvent(event(.leftMouseUp, to))
            try await settle()
            let expected = layout == .vertical ? [tea, meeting, parcel] : [meeting, tea, parcel]
            try check(model.ambientTasks.map(\.id) == expected && model.taskOrder == expected
                      && window.frame.origin == origin && model.primaryTimerEntry?.deadline == deadline,
                      "Dropping a \(layout.rawValue) capsule on its neighbor saves its new position without moving the window or pausing the timer")
        }
        func compactTargets(_ view: NSView) -> [WindowDragArea.DragView] {
            (view as? WindowDragArea.DragView).map { [$0] } ?? view.subviews.flatMap(compactTargets)
        }
        model.closeLibraryCard(tea)
        model.closeLibraryCard(meeting)
        model.closeLibraryCard(parcel)
        try check(model.visibleTasks.isEmpty, "Closed projects leave the capsule")
        // Both real command jobs stay in the model decision while the person switches between them.
        model.settings.main = Endpoint(baseURL: "http://127.0.0.1:19244", model: "fixture")
        model.agent.completionOverride = { _ in
            try await Task.sleep(for: .seconds(90))
            throw CancellationError()
        }
        model.startCommand("Estimate travel time", forceNewTask: true)
        model.startCommand("Calculate shipping costs", forceNewTask: true)
        let pending = model.commandRuns.compactMap { $0.context?.placeholderID }
        let jobs = model.commandRuns.compactMap(\.job)
        defer { for job in jobs { job.cancel() } }
        try check(pending.count == 2, "Both requests have their own preparation card")
        host.rootView = AnyView(CalmStrip(model: model))
        window.setContentSize(model.compactSize)
        try await settle()
        for index in pending.indices {
            let id = pending[index]
            model.openTaskConversation(pending[1 - index])
            try await settle()
            guard let target = compactTargets(host).first(where: { $0.identifier?.rawValue == id.uuidString && $0.bounds.width > 50 })
            else { throw AppError.message("Missing rendered preparation card") }
            click(target.convert(NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil))
            try await settle()
            try check(model.commandPanelVisible && model.conversationTaskID == id && model.commandRuns.count == 2,
                      "Clicking a preparing capsule opens its own conversation while both requests continue")
        }
        model.openLibraryCard(pending[0])
        try check(model.commandPanelVisible && model.conversationTaskID == pending[0],
                  "The Tasks list opens the older preparation card's own conversation")
        for id in pending { model.stopCommand(for: id) }
        for job in jobs { await job.value }
        print(JSONText.encode(["ok": true, "remaining": model.orderedTasks.map { ["id": $0.id.uuidString, "title": $0.title] }]))
    }
}
#endif
