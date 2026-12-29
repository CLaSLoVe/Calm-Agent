#if DEBUG
import AppKit
import Combine
import SwiftUI

@MainActor
enum LibraryCheck {
    static func run() async throws -> [String] {
        let folder = URL(fileURLWithPath: "/tmp/ferrila-library-check")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var checks = try await TaskDismissalCheck.commandDrag(in: folder)
        try await checkPrompts(&checks)
        func check(_ value: Bool, _ name: String) throws {
            try StateMachineCheck.require(value, name, &checks)
        }
        let suite = "orvlet.library.check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.settings.autoAdapt = false
        model.settings.reduceMotion = true
        model.settings.capsuleMode = .floating
        model.settings.appearance = .light
        defer {
            model.cardLibraryWindow?.close()
            model.taskClock?.invalidate()
            model.floatingWindows.reset()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: model.libraryPreviewRoot)
        }
        checks += try await InstalledAppearanceCheck.run(folder: folder, runtime: model.taskCode)
        let tea = try model.startTimer(seconds: 900, title: "Tea")
        let focus = try model.startTimer(seconds: 900, title: "Focus")
        var calendar = SideTask(kind: .calendar, title: "Design review")
        calendar.status = "Friday, 10:30 – 11:15"
        calendar.liveValues = ["eventDate": "Friday, December 11", "eventTime": "10:30 – 11:15", "eventLocation": "Studio 3"]
        model.sideTasks.append(calendar)
        model.commitTaskChanges()
        let notes = try model.work.retain(title: "Weaving", values: ["pattern": "Twill"],
            definition: WorkDefinition(), design: WorkDesign(), goalID: nil)
        let loom = try model.presentWork([notes], layout: .single, title: "Weaving")[0]
        model.favoriteLibraryCards([tea, loom], true)
        model.renameLibraryCard(loom, to: "Fabric samples")
        model.openIndependent(loom, at: NSPoint(x: -16500, y: -16500), groupTimers: false)
        try await Task.sleep(for: .milliseconds(450))
        model.closeLibraryCard(loom)
        model.closeLibraryCard(tea)
        try check(model.timerEntries.map(\.id) == [focus] && model.timerEntries.first?.deadline != nil,
                  "Closing a single project preserves an unrelated same-duration countdown")
        model.pointerInside = true
        model.refreshStackAttention()
        let shell = ShellPanel(contentRect: NSRect(origin: NSPoint(x: -16000, y: -16000), size: model.fullCompactSize),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let strip = NSHostingView(rootView: AnyView(CalmStrip(model: model)))
        shell.contentView = strip
        shell.orderBack(nil)
        defer { shell.orderOut(nil) }
        func pressControl(_ id: String, in view: NSView) throws {
            let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            guard let item = DebugHarness.accessibleElement(id, in: view), item.responds(to: action) else {
                throw AppError.message("Missing control " + id)
            }
            _ = item.perform(action)
        }
        try await Task.sleep(for: .milliseconds(200))
        try pressControl("capsule-active-windows", in: strip)
        try await Task.sleep(for: .milliseconds(120))
        try check(model.cardLibraryWindow == nil && model.taskShelfVisible && Set(model.quickTasks.map(\.id)) == [calendar.id, focus],
                  "The floating toolbar lists open windows and excludes closed projects and timers")
        try pressControl("capsule-active-windows", in: strip)
        model.pointerInside = false
        try check(!model.taskShelfVisible, "A second press closes the list")
        strip.rootView = AnyView(PinnedTasksButton(model: model))
        try await Task.sleep(for: .milliseconds(120))
        try pressControl("capsule-tasks", in: strip)
        try await Task.sleep(for: .milliseconds(120))
        try check(model.taskShelfVisible && model.cardLibraryWindow == nil && Set(model.quickTasks.map(\.id)) == [calendar.id, focus],
                  "Tasks opens the quick list with only open cards and no new window")
        guard let size = model.shellContentSize else { throw AppError.message("Missing quick list size") }
        shell.setContentSize(size)
        let bounds = NSRect(origin: .zero, size: size)
        model.shellLayout = ShellLayout(frame: bounds, compact: .zero, content: bounds, edge: nil)
        strip.rootView = AnyView(ContentView(model: model).preferredColorScheme(.light))
        try await Task.sleep(for: .milliseconds(250))
        try await SideScreenCheck.snapshot(shell, path: folder.appendingPathComponent("shelf.png").path)
        let originalOrder = model.quickTasks.map(\.id)
        func rowDrag(_ from: NSPoint, _ to: NSPoint, flags: NSEvent.ModifierFlags = []) {
            for (type, location) in [(NSEvent.EventType.leftMouseDown, from), (.leftMouseDragged, to), (.leftMouseUp, to)] {
                shell.sendEvent(NSEvent.mouseEvent(with: type, location: location, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: shell.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
            }
        }
        let origin = shell.frame.origin
        rowDrag(NSPoint(x: 95, y: size.height - 33), NSPoint(x: 95, y: size.height - 79))
        try await Task.sleep(for: .milliseconds(180))
        try check(model.quickTasks.map(\.id) == Array(originalOrder.reversed()) && shell.frame.origin == origin,
                  "Dragging a quick row reorders the list without moving the panel")
        let limit = model.settings.compactTaskLimit
        model.settings.compactTaskLimit = 1
        try await Task.sleep(for: .milliseconds(150))
        try await SideScreenCheck.snapshot(shell, path: folder.appendingPathComponent("shelf-reordered.png").path)
        guard let overflow = model.quickTasks.first(where: { task in !model.ambientTasks.contains { $0.id == task.id } })?.id
        else { throw AppError.message("The limited strip must leave a second row on the shelf") }
        func handle(_ view: NSView) -> WindowDragArea.DragView? {
            if let drag = view as? WindowDragArea.DragView, drag.identifier?.rawValue == overflow.uuidString,
               drag.onOutsideDrop != nil, drag.dragPosition != nil { return drag }
            return view.subviews.lazy.compactMap { handle($0) }.first
        }
        guard let drag = handle(strip) else { throw AppError.message("Missing drag area for the overflow row") }
        let start = drag.convert(NSPoint(x: drag.bounds.midX, y: drag.bounds.midY), to: nil)
        rowDrag(start, NSPoint(x: shell.frame.width + 90, y: start.y), flags: [.command, .shift])
        try await Task.sleep(for: .milliseconds(200))
        try await SideScreenCheck.snapshot(shell, path: folder.appendingPathComponent("shelf-undo.png").path)
        try check(model.pendingCardTrash[overflow]?.owner == model.capsuleOwner(overflow),
                  "Command-Shift drag reaches the visible shelf row beyond the capsule limit")
        try pressControl("shelf-trash-undo-" + overflow.uuidString, in: strip)
        model.settings.compactTaskLimit = limit
        try await Task.sleep(for: .milliseconds(150))
        try check(model.pendingCardTrash.isEmpty && model.quickTasks.map(\.id) == Array(originalOrder.reversed()),
                  "Undo in the task list keeps the open cards in order")
        try pressControl("shelf-toggle-" + focus.uuidString, in: strip)
        try await Task.sleep(for: .milliseconds(120))
        try check(model.taskShelfVisible && model.timerEntries.first?.deadline == nil && model.cardLibraryWindow == nil,
                  "Pause works inside the quick list")
        try pressControl("shelf-toggle-" + focus.uuidString, in: strip)
        model.libraryUsed(tea)
        try pressControl("shelf-all-cards", in: strip)
        try await Task.sleep(for: .milliseconds(120))
        try check(!model.taskShelfVisible && model.timerEntries.first?.deadline != nil, "All Cards leaves the quick list and preserves running tasks")
        guard let window = model.cardLibraryWindow, let host = window.contentView else { throw AppError.message("No card manager") }
        // Resizing a titled window can move it onto the nearest display.
        func showOffscreen(_ size: NSSize? = nil) throws {
            window.orderOut(nil)
            if let size { window.setContentSize(size) }
            window.setFrameOrigin(NSPoint(x: -16000, y: -16000))
            guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
                throw AppError.message("Could not place the test library offscreen")
            }
            window.orderBack(nil)
        }
        try showOffscreen()
        func render(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(350))
            host.layoutSubtreeIfNeeded()
            try await SideScreenCheck.snapshot(window, path: folder.appendingPathComponent(name + ".png").path)
        }
        func press(_ id: String) throws { try pressControl(id, in: host) }
        guard let teaItem = model.libraryItems.first(where: { $0.id == tea }),
              let focusItem = model.libraryItems.first(where: { $0.id == focus }),
              let renderer = (window as? CardLibraryWindow)?.previews else { throw AppError.message("Missing preview fixtures") }
        let frozen = model.libraryPreview(teaItem)
        let live = model.libraryPreview(focusItem)
        try check(frozen.values["timerSubject"] == "Tea" && live.values["timerSubject"] == "Focus" &&
            frozen.values["remaining"] != "00:00", "Unopened timer previews keep distinct subjects and the paused reading")
        let rendered = await renderer.image(frozen, dark: false, accent: model.settings.theme.hex)
        try check(rendered?.size.width == 340 && rendered?.size.height == 206 && (rendered?.representations.first?.pixelsWide ?? 0) >= 680 && model.libraryQuickTask(tea) == nil,
                  "A closed card renders its saved layout at tile size without opening a task")
        func cardFrame(_ id: UUID) throws -> NSRect {
            guard let node = DebugHarness.accessibleElement("library-card-" + id.uuidString, in: host),
                  let frame = (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue,
                  !frame.isEmpty else { throw AppError.message("Missing library tile frame") }
            return frame
        }
        model.settings.reduceMotion = false
        // Library usage timestamps coalesce repeated signals for one second.
        try await Task.sleep(for: .milliseconds(1000))
        try await render("grid")
        let before = try [cardFrame(tea), cardFrame(focus)]
        try press("library-favorite-" + focus.uuidString)
        try await render("grid-star")
        let starred = try [cardFrame(tea), cardFrame(focus)]
        try check(LibraryRecord.load(defaults)[focus]?.favorite == true && before == starred &&
                  DebugHarness.accessibleElement("library-delete-" + focus.uuidString, in: host) != nil,
                  "Starring a tile protects it without opening, resizing or reordering it")
        try press("library-favorite-" + focus.uuidString)
        try await Task.sleep(for: .milliseconds(160))
        try check(!model.isFavoriteCard(focus) && model.isFavoriteCard(tea), "A second tap unprotects only the chosen tile")
        try press("library-toggle-" + focus.uuidString)
        try await render("grid-paused")
        let paused = try [cardFrame(tea), cardFrame(focus)]
        try check(model.timerEntries.first?.deadline == nil && paused == before && before[0] != before[1],
                  "Pausing in Cards keeps both buttons and neighbors in place \(before) -> \(paused)")
        model.settings.reduceMotion = true
        try press("library-toggle-" + focus.uuidString)
        try await render("grid-resumed")
        let resumed = try [cardFrame(tea), cardFrame(focus)]
        try check(model.timerEntries.first?.deadline != nil && resumed == before,
                  "Resume with reduced motion keeps the same tile positions")
        try press("library-recent")
        try await render("recent")
        let recent = try cardFrame(focus)
        try check(recent.origin == before[0].origin && recent.origin != before[1].origin,
                  "Recent reflects real use when visited")
        try press("library-builtIn")
        try await Task.sleep(for:.milliseconds(1050))
        try await render("built-in")
        let gallerySize = host.bounds.size
        try showOffscreen(NSSize(width: 1440, height: 1060))
        try await render("built-in-all")
        try showOffscreen(gallerySize)
        host.layoutSubtreeIfNeeded()
        try check(InstalledProject.catalog.contains {
            DebugHarness.accessibleElement("library-card-" + $0.id.uuidString, in: host) != nil
        } && DebugHarness.accessibleElement("library-card-" + focus.uuidString, in: host) == nil,
            "Built-in shows preinstalled projects separately")
        (window as? CardLibraryWindow)?.commands.send("a")
        try await GoalProtocolCheck.waitFor {
            DebugHarness.accessibleElement("library-batch-delete", in: host) != nil
        }
        try await render("built-in-selection")
        try check(DebugHarness.accessibleElement("library-batch-delete", in:host) != nil,
                  "The built-in section exposes deletion through the normal batch control")
        try press("library-all")
        try await render("back-to-all")
        let plain = try cardFrame(tea)
        (window as? CardLibraryWindow)?.commands.send("a")
        try await render("selection")
        let chosen = try cardFrame(tea)
        try check(plain == chosen, "Revealing selection controls preserves tile geometry")
        try check(DebugHarness.accessibleElement("library-rename-" + tea.uuidString, in: host) != nil,
                  "Selected cards expose the rename pencil")
        try check(LibraryRecord.load(defaults)[loom]?.name == "Fabric samples", "Rename survives metadata reload")
        try check(model.libraryItems.contains { $0.id == loom && !$0.isOpen && $0.favorite && $0.title == "Fabric samples" }
            && model.floatingWindows.panel(for: loom) == nil && model.work.view(loom)?.closed == true,
            "Opening the manager leaves the saved project unloaded")
        try press("library-list")
        model.settings.appearance = .dark
        try await render("list")
        try press("library-favorites")
        try await render("favorites")
        try check(DebugHarness.accessibleElement("library-card-" + tea.uuidString, in: host) != nil
            && DebugHarness.accessibleElement("library-card-" + focus.uuidString, in: host) == nil,
            "Favorites filters the actual rendered list")
        let ids: [UUID] = [tea, focus, calendar.id, loom]
        var selected = CardLibrarySelection()
        selected.click(tea, ordered: ids, modifiers: [])
        selected.click(calendar.id, ordered: ids, modifiers: .shift)
        selected.click(focus, ordered: ids, modifiers: .command)
        try check(selected.ids == [tea, calendar.id], "Shift extends and Command toggles the selected range")
        (window as? CardLibraryWindow)?.commands.send("a")
        try await Task.sleep(for: .milliseconds(150))
        (window as? CardLibraryWindow)?.commands.send("delete")
        try await render("favorites-protected")
        try check(DebugHarness.accessibleElement("library-protected", in: host) != nil && model.trashedTasks.isEmpty,
                  "Delete in Favorites explains the lock and leaves the selected cards intact")
        let mixed = await model.trashLibraryCards([tea, focus])
        await model.deleteHistoryTasks([loom])
        try check(mixed.isEmpty && model.work.view(loom) != nil && model.trashedTasks.isEmpty,
                  "History and mixed batch deletion cannot remove a favorite or partially apply the batch")
        for id in [tea, loom] {
            try press("library-favorite-" + id.uuidString)
            try await Task.sleep(for: .milliseconds(170))
        }
        try check(!model.isFavoriteCard(tea) && !model.isFavoriteCard(loom) && model.work.view(loom)?.closed == true,
                  "Unstarring in list mode leaves a closed card closed")
        let deleted = await model.trashLibraryCards([tea, loom])
        try await render("undo")
        try check(deleted == [tea, loom] && model.work.view(loom) == nil && model.work.artifact(notes) == nil,
                  "Batch trash removes both cards from active projects")
        (window as? CardLibraryWindow)?.commands.send("z")
        try await Task.sleep(for: .milliseconds(150))
        try check(model.work.artifact(notes)?.values["pattern"] == "Twill" && model.work.view(loom)?.closed == true
            && model.trashedTasks.isEmpty && model.libraryQuickTask(tea) == nil, "Undo restores the same data without launching work")
        model.openLibraryCard(loom)
        try check(model.floatingWindows.panel(for: loom) != nil && model.libraryQuickTask(loom)?.title == "Fabric samples",
                  "Reopening restores the window and user name")
        model.foldLibraryCard(loom)
        try check(!model.detachedIDs.contains(loom) && model.visibleTasks.contains { $0.id == loom }, "Folding returns to the capsule")
        model.beginAmbientRequest("Organize my cards")
        model.agent.nativeRequestActive = true
        model.agent.currentRequest = "Organize my cards"
        let observed = try await model.agent.execute("card_library", ["operation": "inspect", "authorization": "requested"])
        guard let rows = observed["cards"] as? [[String: Any]],
              let token = rows.first(where: { $0["title"] as? String == "Focus" })?["binding"] as? String
        else { throw AppError.message("Missing card binding") }
        let action: [String: Any] = ["operation":"favorite", "bindings":[token], "authorization":"requested"]
        let response = try await model.agent.execute("card_library", action)
        try check(response["verified"] as? Bool == true && response["confirmedBindings"] as? [String] == [token] && model.libraryItems.contains { $0.id == focus && $0.favorite },
                  "Agent controls the bound project through the common catalog")
        let stale = try await model.agent.execute("card_library", ["operation":"close","bindings":[token],"authorization":"requested"])
        try check(stale["verified"] as? Bool == false && model.timerEntries.first?.deadline != nil, "A stale binding cannot close a card")
        window.orderOut(nil)
        model.collapse()
        model.settings.compactLayout = .vertical
        // Keep one of the four rows in overflow, independent of new-user defaults.
        model.settings.compactTaskLimit = 3
        model.pointerInside = true
        model.refreshStackAttention()
        shell.setContentSize(model.fullCompactSize)
        strip.rootView = AnyView(CalmStrip(model: model).background(CalmVisualStyle.windowFill(.light)).preferredColorScheme(.light))
        try await Task.sleep(for: .milliseconds(250))
        let frames = model.compactSourceFrames
        let originalSize = model.fullCompactSize
        let timerDeadline = model.timerEntries.first?.deadline
        try check(frames[focus] != nil && frames[loom] != nil, "Timer and project have distinct rendered capsule rows")
        try check(model.requestCardID != nil && model.ambientTasks.count == 3
            && !model.ambientTasks.contains { $0.id == model.requestCardID },
            "The pending request starts in overflow before the countdown")
        let refresh = try await model.agent.execute("card_library",["operation":"inspect","authorization":"requested"])
        let targets = (refresh["cards"] as? [[String:Any]] ?? []).compactMap { row -> String? in
            guard let name = row["title"] as? String, ["Focus","Fabric samples"].contains(name) else { return nil }
            return row["binding"] as? String
        }
        let folded = try await model.agent.execute("card_library",["operation":"fold","bindings":targets,"authorization":"requested"])
        try check(targets.count == 2 && folded["confirmed"] as? Int == 2 && folded["verified"] as? Bool == true,
            "A batch confirms both rendered capsules with independent identities")
        CardCommands(model: model, id: focus).delete.perform()
        try check(model.pendingCardTrash[focus] == nil && model.isFavoriteCard(focus),
                  "A stale menu cannot schedule a favorite for deletion")
        model.favoriteLibraryCards([focus], false)
        CardCommands(model: model, id: focus).delete.perform()
        try await Task.sleep(for: .milliseconds(200))
        try await SideScreenCheck.snapshot(shell, path: folder.appendingPathComponent("capsule-undo.png").path)
        try pressControl("capsule-trash-undo-" + focus.uuidString, in: strip)
        try await Task.sleep(for: .milliseconds(100))
        try check(model.pendingCardTrash[focus] == nil && model.timerEntries.first?.deadline == timerDeadline
            && model.compactSourceFrames == frames, "Undo keeps the running timer and its original position")
        let previousDeletion = model.libraryDeletion
        CardCommands(model: model, id: loom).delete.perform()
        try check(model.pendingCardTrash[loom] != nil, "The project can be scheduled before it is starred")
        model.favoriteLibraryCards([loom], true)
        try check(model.pendingCardTrash[loom] == nil && model.work.view(loom) != nil, "Starring a pending project cancels deletion")
        model.favoriteLibraryCards([loom], false)
        CardCommands(model: model, id: loom).delete.perform()
        model.pointerInside = false
        model.refreshStackAttention()
        for number in [3, 2, 1] {
            try await Task.sleep(for: .milliseconds(number == 3 ? 200 : 1000))
            try check(model.pendingCardTrash[loom] != nil && model.work.view(loom) != nil
                && model.compactSize == originalSize && model.compactSourceFrames == frames,
                "All rows stay in place during the inline trash countdown (\(number))")
            try await SideScreenCheck.snapshot(shell, path: folder.appendingPathComponent("capsule-trash-\(number).png").path)
        }
        try await Task.sleep(for: .milliseconds(1050))
        try check(model.pendingCardTrash.isEmpty && model.work.snapshot.trash?[loom] != nil
            && !model.ambientTasks.contains { $0.id == loom }, "The expired project leaves the strip and enters Trash")
        try check(model.libraryDeletion == previousDeletion && model.libraryUndoPanel == nil
            && model.timerEntries.first?.deadline == timerDeadline, "No second undo prompt or interruption to the timer")
        try check(model.ambientTasks.contains { $0.id == model.requestCardID } && model.fullCompactSize == originalSize,
                  "The overflow row fills the slot only after expiry")
        model.settings.compactTaskLimit = 6
        CardCommands(model: model, id: calendar.id).delete.perform()
        try await Task.sleep(for: .milliseconds(3300))
        try check(model.work.snapshot.trash?[calendar.id] != nil && model.fullCompactSize.height < originalSize.height,
                  "With no overflow the strip shrinks after the calendar countdown")
        shell.setContentSize(model.fullCompactSize)
        try await Task.sleep(for: .milliseconds(150))
        try await SideScreenCheck.snapshot(shell, path: folder.appendingPathComponent("capsule-after.png").path)

        try showOffscreen(window.contentMinSize)
        try await Task.sleep(for: .milliseconds(200))
        try check(DebugHarness.accessibleElement("library-empty-trash", in: host) == nil,
                  "Empty Trash stays out of ordinary library sections")
        try press("library-trash")
        try await render("trash-list")
        let originals = Set(model.trashedTasks.map(\.id))
        try check(originals == [loom, calendar.id] && DebugHarness.accessibleElement("library-search", in: host) == nil,
                  "A short Trash list has two different saved cards and no redundant search field")
        try press("library-empty-trash")
        try await render("trash-confirm")
        try press("library-cancel-empty-trash")
        try await Task.sleep(for: .milliseconds(200))
        try check(Set(model.trashedTasks.map(\.id)) == originals, "Cancelling Empty Trash keeps all entries")
        model.settings.appearance = .light
        try press("library-grid")
        try await render("trash-grid")
        try press("library-empty-trash")
        try await render("trash-confirm-light")
        let late = await model.trashLibraryCards([tea], offerUndo: false)
        try await Task.sleep(for: .milliseconds(160))
        try press("library-confirm-empty-trash")
        try await render("trash-late")
        try check(late == [tea] && model.trashedTasks.map(\.id) == [tea] && model.work.artifact(notes) == nil
            && model.libraryMetadata[loom] == nil && model.timerEntries.first?.deadline == timerDeadline,
            "Empty Trash permanently removes exactly the confirmed entries, preserving new arrivals and a running card")
        let archived = Set((1...8).map { index in
            let id = UUID()
            model.appendMessage("Archived note \(index)", isUser: true, taskID: id)
            return id
        })
        await model.deleteHistoryTasks(archived)
        try await render("trash-with-search")
        guard let field = DebugHarness.accessibleElement("library-search", in: host),
              field.responds(to: NSSelectorFromString("accessibilityFrame")),
              let searchFrame = (field.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue else {
            throw AppError.message("Missing search in a longer Trash list")
        }
        try check(model.trashedTasks.count == 9, "Trash includes the newer card and all eight archived conversations")
        try check(searchFrame.width >= 70 && window.frame.contains(searchFrame)
            && host.bounds.width >= CardLibraryView.minimumSize.width,
            "The minimum width keeps search usable beside Empty Trash (field \(searchFrame), window \(window.frame))")
        try press("library-empty-trash")
        try await Task.sleep(for: .milliseconds(200))
        try press("library-confirm-empty-trash")
        try await render("trash-empty")
        let saved = AppModel(defaults: defaults)
        defer { saved.taskClock?.invalidate(); saved.taskRuntime.stopAll(); saved.browser.dispose() }
        try check(model.trashedTasks.isEmpty && saved.trashedTasks.isEmpty
            && saved.work.view(focus) != nil && saved.work.snapshot.recycledResults?.isEmpty != false
            && DebugHarness.accessibleElement("library-empty-trash", in: host) == nil,
            "An empty Trash has no destructive shortcut and stays empty after reload")
        return checks
    }

    private static func checkPrompts(_ checks: inout [String]) async throws {
        var displayed: [NSWindow] = []
        let prompts = OperationPrompts { displayed.append($0) }
        defer { prompts.cancelAll() }
        func prompt(_ title: String) -> NSAlert {
            let alert = NSAlert()
            alert.messageText = title
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Allow Once")
            return alert
        }
        func ask(_ alert: NSAlert, for duration: Duration = .seconds(5)) -> Task<NSApplication.ModalResponse?, Never> {
            Task { try? await prompts.answer(alert, until: .now + duration) }
        }
        let first = prompt("Move the selected cards to Trash?")
        let second = prompt("Share the selected file?")
        second.addButton(withTitle: "Always Allow This Exact Request")
        let pending = ask(first)
        try await GoalProtocolCheck.waitFor { displayed.count == 1 }
        let queued = ask(second)
        let expired = await ask(prompt("Expired request"), for: .milliseconds(50)).value
        try StateMachineCheck.require(expired == nil && displayed == [first.window] && NSApp.modalWindow == nil &&
            !first.window.isVisible, "A queued approval can expire without surfacing or entering app-modal mode", &checks)
        first.buttons[1].performClick(nil)
        let answer = await pending.value
        try StateMachineCheck.require(answer == .alertSecondButtonReturn && displayed.last === second.window,
            "Only an explicit press approves, then the next request gets its own controls", &checks)
        first.buttons[1].performClick(nil)
        second.buttons[2].performClick(nil)
        let remembered = await queued.value
        try StateMachineCheck.require(remembered == .alertThirdButtonReturn && displayed.count == 2,
            "Previous controls cannot approve a later prompt or change the selected grant", &checks)
        let cancelled = ask(prompt("Stop waiting"))
        try await GoalProtocolCheck.waitFor { displayed.count == 3 }
        cancelled.cancel()
        let stopped = await cancelled.value
        let visible = ask(prompt("First"))
        try await GoalProtocolCheck.waitFor { displayed.count == 4 }
        let waiting = ask(prompt("Second"))
        try await Task.sleep(for: .milliseconds(40))
        prompts.cancelAll()
        let a = await visible.value, b = await waiting.value
        try StateMachineCheck.require(stopped == nil && a == nil && b == nil && displayed.count == 4 &&
            displayed.allSatisfy { !$0.isVisible } && NSApp.modalWindow == nil,
            "Cancelling a task or quitting denies pending requests without revealing another prompt", &checks)
    }
}
#endif
