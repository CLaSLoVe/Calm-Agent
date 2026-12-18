#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum EdgeStripCheck {
    static func run() async throws -> [String] {
        var checks: [String] = []
        let focus = BackgroundFocusCheck()
        func check(_ ok: Bool, _ label: String) throws {
            try StateMachineCheck.require(ok, label, &checks)
        }
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"compactLayout":"horizontal"}"#.utf8))
        try check(legacy.capsuleMode == .floating && legacy.compactLayout == .horizontal,
                  "Existing users retain their floating orientation")
        let suite = "orvlet.edge-strip." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.settings = AppSettings()
        model.settings.appearance = .light
        model.settings.theme = .sky
        model.settings.reduceMotion = true
        model.settings.autoAdapt = false
        model.settings.compactTaskLimit = 4
        model.predictionEngine.enabled = false
        model.persistHistory = false
        var music = SideTask(kind: .web, title: "Calm You")
        music.listening = true
        music.playing = true
        var harbor = SideTask(kind: .result, title: "海边日记")
        harbor.scratchpad = .note("风和日丽")
        harbor.status = "4 字"
        var forest = SideTask(kind: .result, title: "林间日记")
        forest.scratchpad = .note("松涛阵阵")
        forest.status = "4 字"
        let tea = try SideTask.countdown(seconds: 300, title: "Tea", receivedAt: Date())
        model.sideTasks = [music, harbor, forest, tea]
        model.taskOrder = model.sideTasks.map(\.id)
        model.pointerChanged(true)
        let screen = NSRect(x: -18000, y: -18000, width: 1440, height: 950)
        let display = PresentationDisplay(frame: screen, visible: screen.insetBy(dx: 10, dy: 26), identifier: "primary")
        let other = PresentationDisplay(frame: screen.offsetBy(dx: -1440, dy: 0),
            visible: display.visible.offsetBy(dx: -1440, dy: 0), identifier: "other")
        var screens = [display, other]
        let original = NSRect(origin: NSPoint(x: screen.minX + 230, y: screen.maxY - 310), size: model.fullCompactSize)
        defaults.set(NSStringFromRect(original), forKey: "capsule.parkingFrame")
        let delegate = AppDelegate(model: model)
        delegate.capsuleDisplays = { screens }
        let panel = ShellPanel(contentRect: delegate.restoredCompactFrame(), styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let host = NSHostingView(rootView: ContentView(model: model))
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        let container = NSView(frame: NSRect(origin: .zero, size: original.size))
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        host.frame = container.bounds
        container.addSubview(host)
        panel.contentView = container
        delegate.panel = panel
        panel.delegate = delegate
        model.onResize = { [weak delegate] in delegate?.resize(to: $0) }
        model.onEdgeMove = { [weak delegate] in delegate?.moveEdgeStrip($0) }
        delegate.resize(to: model.windowSize)
        panel.orderBack(nil)
        let settings = NSPanel(contentRect: NSRect(x: -15000, y: -15500, width: 520, height: 710),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let settingsHost = NSHostingView(rootView: SettingsView(model: model))
        settings.contentView = settingsHost
        settings.orderBack(nil)
        defer {
            model.onResize = nil
            model.edgeHover.reset()
            settings.orderOut(nil)
            panel.orderOut(nil)
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            model.floatingWindows.reset()
            defaults.removePersistentDomain(forName: suite)
        }

        func settle(_ ms: Int = 80) async throws {
            try await Task.sleep(for: .milliseconds(ms))
            host.layoutSubtreeIfNeeded()
        }
        func capture(_ name: String) async throws {
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-edge-" + name + ".png")
        }
        func views<T: NSView>(_ root: NSView, _: T.Type) -> [T] {
            (root as? T).map { [$0] } ?? root.subviews.flatMap { views($0, T.self) }
        }
        func segment(_ label: String) throws {
            for picker in views(settingsHost, NSSegmentedControl.self) {
                guard let index = (0..<picker.segmentCount).first(where: { picker.label(forSegment: $0) == label }) else { continue }
                picker.selectedSegment = index
                if picker.sendAction(picker.action, to: picker.target) { return }
            }
            throw AppError.message("Missing settings segment " + label)
        }
        func point(_ id: UUID, _ dx: CGFloat = 0, _ dy: CGFloat = 0) throws -> NSPoint {
            let strip = model.edgeStrip
            guard let slot = strip.rows[id] else { throw AppError.message("Missing edge row") }
            let rect = strip.screenRect(slot, in: model.shellLayout.compact)
            return NSPoint(x: rect.midX + dx, y: rect.midY + dy)
        }
        func event(_ type: NSEvent.EventType, _ point: NSPoint, flags: NSEvent.ModifierFlags = [], clicks: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: panel.convertPoint(fromScreen: point), modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: clicks, pressure: 1)!
        }
        func hover(_ point: NSPoint?) throws {
            guard let area = views(host, EdgeStripTracking.Area.self).first else { throw AppError.message("Missing edge tracking") }
            if let point { area.mouseMoved(with: event(.mouseMoved, point)) }
            else { area.mouseExited(with: event(.mouseMoved, .zero)) }
        }
        func click(_ point: NSPoint) {
            panel.sendEvent(event(.leftMouseDown, point))
            panel.sendEvent(event(.leftMouseUp, point))
        }
        func tool(_ button: CapsuleTool?) -> NSPoint {
            if !model.docked, let button {
                let rect = model.shellLayout.compact.stripRect(model.floatingStrip.toolbar)
                let actions = CapsuleTool.allCases
                return NSPoint(x: rect.minX + 14 + CGFloat(actions.firstIndex(of: button)!) * 92 / 3, y: rect.midY)
            }
            let strip = model.edgeStrip
            let rect = strip.screenRect(strip.toolbar, in: model.shellLayout.compact)
            return NSPoint(x: rect.minX + strip.toolCenter(button).x, y: rect.midY)
        }
        func drag(_ start: NSPoint, via first: NSPoint, to end: NSPoint, release: NSPoint? = nil, cancel: Bool = false,
                  flags: NSEvent.ModifierFlags = []) async throws {
            panel.sendEvent(event(.leftMouseDown, start, flags: flags))
            panel.sendEvent(event(.leftMouseDragged, first, flags: flags))
            try await settle(45)
            panel.sendEvent(event(.leftMouseDragged, end, flags: flags))
            try await settle(45)
            if cancel {
                let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}",
                    charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
                (panel.firstResponder as? WindowDragArea.DragView)?.keyDown(with: escape)
            }
            panel.sendEvent(event(.leftMouseUp, release ?? end, flags: flags))
            try await settle()
        }
        try await settle(240)
        try check(panel.frame == original, "Floating capsule starts at its original manual drop")
        try await capture("floating")
        let initialTasks = model.sideTasks
        let sky = SideTask(kind: .workspace, title: "星图")
        model.sideTasks = [harbor, sky, music]
        model.taskOrder = model.sideTasks.map(\.id)
        model.reconcileTasks()
        try await settle(180)
        try check(panel.frame.size == NSSize(width: 136, height: 161),
                  "Three floating capsules fit the top grip, four tools and three 34-point rows")
        try await capture("floating-three")
        model.sideTasks = initialTasks
        model.taskOrder = model.sideTasks.map(\.id)
        model.reconcileTasks()
        try await settle()
        let toolbar = model.shellLayout.compact.stripRect(model.floatingStrip.toolbar)
        try check(toolbar.maxY < model.capsuleTarget(for: tea.id).minY &&
                  model.capsuleToolbarContains(tool(.chat)) && !model.capsuleToolbarContains(model.capsuleTarget(for: music.id).origin),
                  "The floating toolbar sits below the rows and its action region excludes the capsules")
        func repeatClick(_ button: CapsuleTool) {
            NSApp.sendEvent(event(.leftMouseDown, tool(button), clicks: 2))
            NSApp.sendEvent(event(.leftMouseUp, tool(button), clicks: 2))
        }
        let monitor = delegate.makeLocalDismissalMonitor()
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        click(tool(.add))
        try await settle()
        try check(model.commandPanelVisible && model.barMode == .newTask, "The floating plus opens a new task")
        model.command = "Unfinished draft"
        repeatClick(.add)
        try await settle()
        try check(!model.commandPanelVisible && model.suspendedBar != nil, "A rapid second click hides the editor without discarding it")
        click(tool(.add))
        try await settle()
        try check(model.commandPanelVisible && model.barMode == .newTask && model.command == "Unfinished draft",
                  "The same plus restores the unfinished new task")
        model.command = ""
        click(tool(.chat))
        try await settle()
        try check(model.commandPanelVisible && model.conversationHistoryVisible, "Chat switches from the editor to history")
        repeatClick(.chat)
        try await settle()
        try check(!model.commandPanelVisible, "Chat toggles closed through the local dismissal monitor")
        click(tool(.library))
        try await settle()
        guard let library = model.cardLibraryWindow else { throw AppError.message("Missing All Cards window") }
        library.setFrameOrigin(NSPoint(x: -16200, y: -16600))
        library.orderBack(nil)
        defer { library.close() }
        repeatClick(.library)
        try await settle()
        try check(!library.isVisible && model.collapsed, "A rapid second click on All Cards puts the library away")
        try await SideScreenCheck.snapshot(settings, path: "/tmp/orvlet-edge-settings.png")
        try segment("Screen edge")
        try await settle(180)
        try check(model.docked && model.settings.compactLayout == .vertical, "General settings switch to screen edge")
        let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(model.settings))
        try check(saved.capsuleMode == .edge, "Screen-edge mode survives settings serialization")
        try await SideScreenCheck.snapshot(settings, path: "/tmp/orvlet-edge-preferences.png")
        try segment("Left")
        try await settle()
        try check(!panel.hasShadow && panel.frame.minX == display.visible.minX && panel.frame.width == 120 &&
            panel.contentView?.layer?.cornerRadius == 0, "An idle dock is flush and has no window rim or shadow")
        try await capture("idle")
        let marks = EdgeStrip.monograms(model.ambientTasks)
        try check(marks[harbor.id] != marks[forest.id] && marks[harbor.id] != nil && marks[forest.id] != nil,
                  "Two equal readings are distinguishable in icon-only mode")
        let iconPoint = try point(harbor.id)
        try hover(iconPoint)
        try hover(nil)
        try await settle(155)
        try check(!model.edgeRevealed, "Briefly crossing an icon does not open the whole strip")
        try hover(iconPoint)
        try await settle(230)
        try check(model.edgeRevealed && model.edgeHoveredID == harbor.id && panel.frame.minX == display.visible.minX &&
            model.capsuleTarget(for: harbor.id).contains(iconPoint), "Hover expands all rows under a stationary pointer")
        try await capture("hover")
        let button = try point(harbor.id, 71)
        let expandedFrame = panel.frame
        try hover(button)
        try await settle()
        click(button)
        try await settle()
        try check(model.collapsed && model.edgeRevealed && panel.frame == expandedFrame &&
                  model.edgeShowsFull(harbor) && !model.edgeShowsFull(forest),
                  "Changing one exposure leaves every row and the toolbar in place")
        let secondButton = try point(forest.id, 71)
        try hover(secondButton)
        try await settle()
        click(secondButton)
        try await settle()
        try check(model.edgeRevealed && panel.frame == expandedFrame && model.edgeShowsFull(forest) &&
                  model.edgeShowsFull(harbor), "A second row can be changed in the same pointer visit")
        try await capture("multi-edit")
        click(secondButton)
        try await settle()
        try check(!model.edgeShowsFull(forest) && model.edgeRevealed, "The same arrow reverses just its own preference")
        try hover(nil)
        try await settle(300)
        try check(!model.edgeRevealed && model.edgeShowsFull(harbor), "Leaving retains the chosen exposure")
        let copy = AppModel(defaults: defaults)
        try check(copy.edgeShowsFull(harbor) && !copy.edgeShowsFull(forest) && copy.edgeParking.edge == .left,
                  "Card exposure and dock side restore from the same profile")
        click(try point(tea.id, 43))
        try await settle()
        try check(model.primaryTimerEntry?.deadline == nil && model.collapsed, "An idle full row's quick control does not open its card")
        try hover(try point(harbor.id))
        try await settle(235)
        let start = try point(harbor.id)
        let target = try point(forest.id)
        try await drag(start, via: NSPoint(x: start.x + 6, y: start.y - 6), to: NSPoint(x: start.x + 8, y: start.y - 8))
        try await drag(start, via: NSPoint(x: start.x + 8, y: start.y), to: NSPoint(x: start.x + 35, y: start.y),
                       flags: [.command, .shift])
        try check(model.pendingCardTrash.isEmpty && model.detachedIDs.isEmpty && model.collapsed &&
            model.ambientTasks.map(\.id) == [music.id, harbor.id, forest.id, tea.id],
            "A diagonal nudge or short modified drag cannot remove, open or reorder a note")
        try await drag(start, via: NSPoint(x: start.x + 1, y: start.y - 10), to: NSPoint(x: target.x + 150, y: target.y))
        try check(model.ambientTasks.map(\.id) == [music.id, forest.id, harbor.id, tea.id] && model.detachedIDs.isEmpty &&
            model.collapsed, "A reorder drifting outside the strip never opens or detaches a card")
        try await settle(200)
        let home = model.edgeParking
        let top = NSPoint(x: display.visible.midX, y: display.visible.maxY - 2)
        try await drag(tool(nil), via: top, to: top, cancel: true)
        try check(model.edgeParking == home && EdgeParking.restore(defaults) == home, "Escape rolls back docking without saving a move")
        for (side, destination) in [(CapsuleEdge.top, top),
            (.right, NSPoint(x: display.visible.maxX - 1, y: display.visible.midY)),
            (.bottom, NSPoint(x: display.visible.midX, y: display.visible.minY + 1)),
            (.left, NSPoint(x: other.visible.minX + 1, y: other.visible.midY))] {
            try hover(nil)
            try hover(try point(forest.id))
            try await settle(235)
            try check(model.edgeRevealed, "The grip is reachable before docking at " + side.rawValue)
            // SwiftUI can report the exit from the old window before AppKit delivers mouse-up.
            model.pointerChanged(false)
            try await drag(tool(nil), via: destination, to: destination)
            let bounds = side == .left ? other.visible : display.visible
            try check(model.edgeParking.edge == side && panel.frame.contains(try point(forest.id)) &&
                bounds.contains(panel.frame) &&
                (side == .top ? panel.frame.maxY == bounds.maxY : side == .bottom ? panel.frame.minY == bounds.minY :
                    side == .left ? panel.frame.minX == bounds.minX : panel.frame.maxX == bounds.maxX),
                "Dragging the real grip docks flush at " + side.rawValue)
            try await capture(side.rawValue)
            try check(model.edgeRevealed && model.capsuleToolbarContains(tool(.chat)),
                      "The toolbar remains available immediately after dropping the grip at " + side.rawValue)
            try await settle(550)
            try check(model.edgeRevealed && !model.stackDimmed && panel.frame.contains(tool(nil)),
                      "Releasing over the moved strip keeps the grip visible and undimmed at " + side.rawValue)
            if side == .top {
                // A tracking-area exit from the old frame is not a departure from the new one.
                guard let tracker = views(host, EdgeStripTracking.Area.self).first else { throw AppError.message("Missing edge tracking") }
                tracker.mouseExited(with: event(.mouseMoved, destination))
                try await settle(310)
                try check(model.edgeRevealed, "A geometry change cannot end the new hover visit")
                let arrow = try point(forest.id, 31, 17)
                try hover(arrow)
                try await settle(65)
                click(arrow)
                try await settle()
                try hover(NSPoint(x: arrow.x - 2, y: arrow.y))
                try await settle(180)
                try check(model.edgeShowsFull(forest) && model.edgeRevealed && model.collapsed,
                          "Changing a horizontal capsule preserves the current visit")
                try hover(nil)
                try await settle(310)
                try check(!model.edgeRevealed && model.edgeShowsFull(forest), "A true exit applies the horizontal preference")
                try hover(try point(forest.id))
                try await settle(205)
                try check(model.edgeRevealed, "Reentering after the preference change opens the entire strip")
                try await capture("top-hover")
            }
        }
        let grip = tool(nil)
        let shifted = NSPoint(x: grip.x, y: grip.y + 25)
        let outside = NSPoint(x: shifted.x + 200, y: shifted.y)
        try await drag(grip, via: shifted, to: shifted, release: outside)
        try await settle(250)
        try check(model.edgeRevealed, "Snapping away from the release point allows time to come back")
        try hover(tool(.chat))
        try await settle(500)
        try check(model.edgeRevealed, "Returning to the toolbar cancels the post-drag collapse")
        try await drag(tool(nil), via: grip, to: grip, release: outside)
        try await settle(750)
        try check(!model.edgeRevealed, "Releasing outside uses the actual mouse-up and does not leave a stuck-open dock")
        model.pointerChanged(true)
        screens = [display]
        delegate.refreshCapsuleDisplay()
        try check(display.visible.contains(panel.frame) && EdgeParking.restore(defaults).displayID == other.identifier,
                  "A disconnected display falls back without losing its dock")
        screens = [display, other]
        delegate.refreshCapsuleDisplay()
        try check(other.visible.contains(panel.frame), "Reconnecting restores the dock to the preferred display")
        try await settle()
        let note = try point(harbor.id)
        click(note)
        try await settle(200)
        try check(!model.collapsed && model.selectedTaskID == harbor.id && model.shellLayout.edge == .right &&
            model.capsuleTarget(for: harbor.id).contains(note), "Click opens the correct note towards the desktop without moving the row")
        try await capture("note")
        panel.sendEvent(event(.leftMouseDown, note, clicks: 2))
        panel.sendEvent(event(.leftMouseUp, note, clicks: 2))
        try await settle()
        try check(model.collapsed, "A second click closes a note without a separate original")
        let source = try point(harbor.id)
        try await drag(source, via: NSPoint(x: source.x + 10, y: source.y + 1),
                       to: NSPoint(x: source.x + 230, y: source.y + 40))
        try check(model.detachedIDs == [harbor.id] && model.floatingWindows.panel(for: harbor.id)?.isVisible == true,
                  "Pulling toward the desktop opens only that note in its own offscreen test window")
        model.returnToCapsule(harbor.id)
        try await settle()
        model.settings.appearance = .dark
        model.edgeCardChoices = Dictionary(uniqueKeysWithValues: model.ambientTasks.map { ($0.id.uuidString, false) })
        delegate.resize(to: model.windowSize)
        try await settle()
        try check(panel.frame.width == 30, "An all-icon shelf occupies only the icon hit area")
        try await capture("dark-icons")
        let retained = model.sideTasks
        let project = SideTask(kind: .workspace, title: "Quiet rain")
        let activity = ProjectActivity()
        var toggles = 0
        activity.update(.running, reading: "17 min", pulse: 0, toggle: true)
        activity.toggle = { toggles += 1 }
        model.sideTasks = [project]
        model.projectActivities[project.id] = activity
        model.reconcileTasks()
        try await settle()
        click(try point(project.id, 43))
        try await settle()
        try check(toggles == 1 && model.collapsed && panel.frame.width == 120,
                  "A running project's direct control works in the idle dock without opening a card")
        model.projectActivities[project.id] = nil
        model.sideTasks = []
        model.reconcileTasks()
        try await settle()
        let add = tool(.add)
        try check(panel.frame.size == NSSize(width: 30, height: 30) && panel.frame.contains(add),
                  "An empty edge keeps a single small New Task target")
        try await capture("empty")
        try hover(add)
        try await settle(200)
        try check(model.edgeRevealed, "A screen change clears the previous drag's hover hold")
        try check(tool(.add) == add, "The empty state's plus stays under the pointer")
        try await capture("empty-revealed")
        var openedSettings = 0
        settings.orderOut(nil)
        model.settingsWindow = settings
        model.onSettings = { openedSettings += 1; settings.orderBack(nil) }
        click(tool(.settings))
        try await settle()
        try check(openedSettings == 1 && settings.isVisible, "Clicking the edge toolbar opens settings once")
        repeatClick(.settings)
        try await settle()
        try check(!settings.isVisible && openedSettings == 1 && model.edgeRevealed,
                  "The second settings click closes only its window and leaves the toolbar available")
        settings.orderBack(nil)
        try hover(nil)
        try await settle(310)
        model.sideTasks = retained
        model.reconcileTasks()
        try await settle()
        model.settings.reduceMotion = false
        let fixed = try point(tea.id)
        try hover(fixed)
        try await settle(375)
        try check(model.edgeRevealed && model.capsuleTarget(for: tea.id).contains(fixed),
                  "An animated expansion keeps the icon under the pointer")
        try hover(nil)
        try await settle(100)
        try hover(fixed)
        try await settle(195)
        try check(model.edgeRevealed, "A brief excursion from the toolbar cancels the pending collapse")
        try hover(nil)
        try await settle(485)
        try check(!model.edgeRevealed && panel.frame.width == 30 && panel.frame.contains(fixed),
                  "Animated exit restores the exact icon footprint")
        model.settings.reduceMotion = true
        try segment("Floating")
        try await settle(180)
        try check(!model.docked && panel.frame == original && panel.hasShadow &&
            defaults.string(forKey: "capsule.parkingFrame") == NSStringFromRect(original) &&
            model.sideTasks.first(where: { $0.id == forest.id })?.scratchpad == forest.scratchpad,
            "Switching back preserves the original floating position, content and manual order")
        try check(!focus.tookFocus, "Dock interactions stay offscreen and do not take focus")
        return checks
    }
}
#endif
