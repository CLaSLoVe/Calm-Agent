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
        func check(_ value: Bool, _ name: String) throws {
            try StateMachineCheck.require(value, name, &checks)
        }
        let suite = "orvlet.library.check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.settings.autoAdapt = false
        model.settings.reduceMotion = true
        model.settings.appearance = .light
        defer {
            model.cardLibraryWindow?.close()
            model.taskClock?.invalidate()
            model.floatingWindows.reset()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: model.libraryPreviewRoot)
        }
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
        func rowDrag(_ from: NSPoint, _ to: NSPoint) {
            for (type, location) in [(NSEvent.EventType.leftMouseDown, from), (.leftMouseDragged, to), (.leftMouseUp, to)] {
                shell.sendEvent(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: shell.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
            }
        }
        let origin = shell.frame.origin
        rowDrag(NSPoint(x: 95, y: size.height - 33), NSPoint(x: 95, y: size.height - 79))
        try await Task.sleep(for: .milliseconds(180))
        try check(model.quickTasks.map(\.id) == Array(originalOrder.reversed()) && shell.frame.origin == origin,
                  "Dragging a quick row reorders the list without moving the panel")
        try pressControl("shelf-toggle-" + focus.uuidString, in: strip)
        try await Task.sleep(for: .milliseconds(120))
        try check(model.taskShelfVisible && model.timerEntries.first?.deadline == nil && model.cardLibraryWindow == nil,
                  "Pause works inside the quick list")
        try pressControl("shelf-toggle-" + focus.uuidString, in: strip)
        try pressControl("shelf-all-cards", in: strip)
        try await Task.sleep(for: .milliseconds(120))
        try check(!model.taskShelfVisible && model.timerEntries.first?.deadline != nil, "All Cards leaves the quick list and preserves running tasks")
        guard let window = model.cardLibraryWindow, let host = window.contentView else { throw AppError.message("No card manager") }
        window.setFrameOrigin(NSPoint(x: -16000, y: -16000))
        window.orderBack(nil)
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
        try await render("grid")
        try press("library-builtIn")
        try await Task.sleep(for:.milliseconds(1050))
        try await render("built-in")
        try check(InstalledProject.catalog.contains {
            DebugHarness.accessibleElement("library-card-" + $0.id.uuidString, in: host) != nil
        } && DebugHarness.accessibleElement("library-card-" + focus.uuidString, in: host) == nil,
            "Built-in shows preinstalled projects separately")
        (window as? CardLibraryWindow)?.commands.send("a")
        try await render("built-in-selection")
        try check(DebugHarness.accessibleElement("library-batch-delete", in:host) != nil,
                  "The built-in section exposes deletion through the normal batch control")
        try press("library-all")
        try await render("back-to-all")
        (window as? CardLibraryWindow)?.commands.send("a")
        try await render("selection")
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
        model.pointerInside = true
        model.refreshStackAttention()
        shell.setContentSize(model.fullCompactSize)
        strip.rootView = AnyView(CalmStrip(model: model).background(CalmVisualStyle.windowFill(.light)).preferredColorScheme(.light))
        try await Task.sleep(for: .milliseconds(250))
        let frames = model.compactSourceFrames
        let originalSize = model.fullCompactSize
        let timerDeadline = model.timerEntries.first?.deadline
        try check(frames[focus] != nil && frames[loom] != nil, "Timer and project have distinct rendered capsule rows")
        let refresh = try await model.agent.execute("card_library",["operation":"inspect","authorization":"requested"])
        let targets = (refresh["cards"] as? [[String:Any]] ?? []).compactMap { row -> String? in
            guard let name = row["title"] as? String, ["Focus","Fabric samples"].contains(name) else { return nil }
            return row["binding"] as? String
        }
        let folded = try await model.agent.execute("card_library",["operation":"fold","bindings":targets,"authorization":"requested"])
        try check(targets.count == 2 && folded["confirmed"] as? Int == 2 && folded["verified"] as? Bool == true,
            "A batch confirms both rendered capsules with independent identities")
        CardCommands(model: model, id: focus, fromCapsule: true).delete.perform()
        try await Task.sleep(for: .milliseconds(200))
        try await SideScreenCheck.snapshot(shell, path: folder.appendingPathComponent("capsule-undo.png").path)
        try pressControl("capsule-trash-undo-" + focus.uuidString, in: strip)
        try await Task.sleep(for: .milliseconds(100))
        try check(model.pendingCapsuleTrash[focus] == nil && model.timerEntries.first?.deadline == timerDeadline
            && model.compactSourceFrames == frames, "Undo keeps the running timer and its original position")
        let previousDeletion = model.libraryDeletion
        CardCommands(model: model, id: loom, fromCapsule: true).delete.perform()
        model.pointerInside = false
        model.refreshStackAttention()
        for number in [3, 2, 1] {
            try await Task.sleep(for: .milliseconds(number == 3 ? 200 : 1000))
            try check(model.pendingCapsuleTrash[loom] != nil && model.work.view(loom) != nil
                && model.compactSize == originalSize && model.compactSourceFrames == frames,
                "All rows stay in place during the inline trash countdown (\(number))")
            try await SideScreenCheck.snapshot(shell, path: folder.appendingPathComponent("capsule-trash-\(number).png").path)
        }
        try await Task.sleep(for: .milliseconds(1050))
        try check(model.pendingCapsuleTrash.isEmpty && model.work.snapshot.trash?[loom] != nil
            && !model.ambientTasks.contains { $0.id == loom }, "The expired project leaves the strip and enters Trash")
        try check(model.libraryDeletion == previousDeletion && model.libraryUndoPanel == nil
            && model.timerEntries.first?.deadline == timerDeadline, "No second undo prompt or interruption to the timer")
        try check(model.ambientTasks.contains { $0.id == model.requestCardID } && model.fullCompactSize == originalSize,
                  "The overflow row fills the slot only after expiry")
        model.settings.compactTaskLimit = 6
        CardCommands(model: model, id: calendar.id, fromCapsule: true).delete.perform()
        try await Task.sleep(for: .milliseconds(3300))
        try check(model.work.snapshot.trash?[calendar.id] != nil && model.fullCompactSize.height < originalSize.height,
                  "With no overflow the strip shrinks after the calendar countdown")
        shell.setContentSize(model.fullCompactSize)
        try await Task.sleep(for: .milliseconds(150))
        try await SideScreenCheck.snapshot(shell, path: folder.appendingPathComponent("capsule-after.png").path)
        return checks
    }
}
#endif
