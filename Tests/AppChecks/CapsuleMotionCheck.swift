#if DEBUG
import AppKit
import SwiftUI

/// Exercises the real shell and drag handles in a nonactivating, offscreen panel.
@MainActor
enum CapsuleMotionCheck {
    static func run() async throws -> [String] {
        var checks: [String] = []
        func check(_ value: Bool, _ name: String) throws {
            try StateMachineCheck.require(value, name, &checks)
        }
        let suite = "orvlet-capsule-motion-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.settings.capsuleMode = .floating
        model.persistHistory = false
        model.settings.autoAdapt = false
        model.settings.compactLayout = .vertical
        model.settings.appearance = .light
        model.settings.reduceMotion = false
        let focus = BackgroundFocusCheck()
        let sibling = try model.startTimer(seconds: 300, title: "Tea")
        let id = try model.startTimer(seconds: 300, title: "Focus")
        let notes = SideTask(kind: .workspace, title: "Notes")
        model.sideTasks.append(notes)
        model.taskOrder = [notes.id, sibling, id]
        model.selectTask(id, expanded: true)

        let screen = NSRect(x: -18000, y: -18000, width: 4000, height: 4000)
        let anchor = NSRect(origin: NSPoint(x: -17400, y: -14800), size: model.compactSize)
        let home = ShellLayout.place(anchor: anchor, content: nil, orientation: .vertical, screen: screen)
        let expanded = ShellLayout.place(anchor: anchor, content: model.shellContentSize, orientation: .vertical, screen: screen)
        let panel = ShellPanel(contentRect: home.frame, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let hosting = NSHostingView(rootView: ContentView(model: model))
        hosting.sizingOptions = []
        model.shellLayout = home
        panel.contentView = hosting
        panel.orderBack(nil)
        defer {
            panel.orderOut(nil)
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
        }
        func show(_ layout: ShellLayout) async throws {
            model.shellLayout = layout
            panel.setFrame(layout.frame, display: true)
            try await Task.sleep(for: .milliseconds(60))
            hosting.layoutSubtreeIfNeeded()
        }
        func capture(_ name: String, from window: NSWindow) async throws {
            try await SideScreenCheck.snapshot(window, path: "/tmp/orvlet-fluid-" + name + ".png")
        }
        try await show(home)
        guard let timerTool = model.timerTool, let source = model.compactSourceFrames[timerTool.id] else {
            throw AppError.message("Missing shared Timer capsule bounds")
        }
        try check(model.compactSourceFrame(for: model.selectedSideTask) == source && model.compactSourceFrames[id] == nil,
                  "Opening the second countdown animates from the shared Timer capsule")
        for (phase, step) in [("opening", 0.18), ("joining", 0.48), ("expanded", 1.0)] {
            let layout = expanded.transitioning(from: home, progress: step, source: source)
            try await show(layout)
            try await capture(phase, from: panel)
            try check(model.shellLayout.compact == anchor && layout.content.size == expanded.content.size,
                      "Capsule anchor and detail typography keep their final size during " + phase)
        }
        let closing = home.transitioning(from: expanded, progress: 0.46, source: source)
        let reversing = expanded.transitioning(from: closing, progress: 0)
        try check(closing.frame == reversing.frame && closing.compact == reversing.compact && closing.reveal == reversing.reveal,
                  "Changing direction mid-reveal resumes at the displayed shell bounds")
        model.collapse()
        try await show(home)
        let delegate = AppDelegate(model: model)
        delegate.panel = panel
        model.onResize = { [weak delegate] size in delegate?.resize(to: size, in: screen) }
        model.settings.reduceMotion = true
        delegate.resize(to: model.windowSize, in: screen)
        model.settings.reduceMotion = false
        if !model.motionReduced && CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
            model.selectTask(id, expanded: true)
            for _ in 0..<25 {
                if let fraction = model.shellLayout.reveal?.fraction, fraction > 0.08 { break }
                try await Task.sleep(for: .milliseconds(6))
            }
            let during = model.shellLayout
            try check(during.reveal?.source == source && (during.reveal?.fraction ?? 0) > 0,
                      "The live display clock opens from the selected compact row")
            model.collapse()
            try check(model.shellLayout.reveal == during.reveal,
                      "Reversing the running animation preserves its displayed contour")
            try await Task.sleep(for: .milliseconds(450))
            try check(panel.frame == home.frame && model.shellLayout.reveal == nil,
                      "The reversed animation lands at its original parked position")
        } else if !model.motionReduced {
            model.selectTask(id, expanded: true)
            try await Task.sleep(for: .milliseconds(450))
            try check(panel.frame == expanded.frame, "A sleeping display settles the expanded shell without display ticks")
            model.collapse()
            try await Task.sleep(for: .milliseconds(450))
            try check(panel.frame == home.frame, "A sleeping display returns the capsule to its parked position")
        }
        func handle(in view: NSView) -> WindowDragArea.DragView? {
            if let drag = view as? WindowDragArea.DragView, drag.identifier?.rawValue == timerTool.id.uuidString,
               drag.onOutsideDrop != nil, drag.bounds.width > 45 { return drag }
            return view.subviews.lazy.compactMap { handle(in: $0) }.first
        }
        guard let drag = handle(in: hosting) else { throw AppError.message("Missing compact drag handle") }
        let origin = drag.convert(NSPoint(x: drag.bounds.midX, y: drag.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType, _ dx: CGFloat, _ dy: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: origin.x + dx, y: origin.y + dy),
                               modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        drag.mouseDown(with: event(.leftMouseDown, 0, 0))
        for (name, dx, dy) in [("peeling", 32.0, -20.0), ("detached", 150.0, -65.0), ("returning", 19.0, -13.0)] {
            drag.mouseDragged(with: event(.leftMouseDragged, dx, dy))
            try await Task.sleep(for: .milliseconds(90))
            guard let preview = drag.dragPreviewPanel else { throw AppError.message("Missing drag preview during " + name) }
            try check(!NSScreen.screens.contains { $0.frame.intersects(preview.frame) } && !preview.isKeyWindow,
                      "Drag preview stays in the offscreen fixture during " + name)
            try check(drag.outsideDropArmed == (name == "detached"), "Close affordance follows the pointer during " + name)
            try await capture(name, from: preview)
        }
        drag.mouseUp(with: event(.leftMouseUp, 19, -13))
        try await Task.sleep(for: .milliseconds(600))
        try check(model.draggingTaskID == nil && drag.dragPreviewPanel == nil && model.visibleTasks.contains { $0.id == id },
                  "Dropping back into the stack restores the capsule and releases the preview")

        guard let index = model.sideTasks.firstIndex(where: { $0.id == id }) else { throw AppError.message("Lost timer") }
        model.sideTasks[index].deadline = Date().addingTimeInterval(-1)
        model.tickTasks()
        try await Task.sleep(for: .milliseconds(220))
        try await capture("attention", from: panel)
        guard let receipt = model.sideTasks[index].pendingTimerReminderID else { throw AppError.message("Missing Focus alarm") }
        try check(model.capsuleAttention[id]?.eventID == receipt && model.capsuleAttention[sibling] == nil
                  && model.compactAttention(for: timerTool)?.eventID == receipt && model.compactAttention(for: notes) == nil,
                  "The running countdown's receipt lights the shared Timer outline and leaves Notes at rest")
        try await Task.sleep(for: .milliseconds(2100))
        try await capture("settled", from: panel)
        model.tickTasks()
        try check(model.capsuleAttention.isEmpty, "A subsequent timer tick leaves both capsule edges at rest")
        model.settings.appearance = .dark
        model.settings.reduceMotion = true
        guard let other = model.sideTasks.firstIndex(where: { $0.id == sibling }) else { throw AppError.message("Missing Tea") }
        model.sideTasks[other].deadline = Date().addingTimeInterval(-1)
        model.tickTasks()
        try await Task.sleep(for: .milliseconds(170))
        try await capture("dark-reduced", from: panel)
        guard let secondReceipt = model.sideTasks[other].pendingTimerReminderID else { throw AppError.message("Missing Tea alarm") }
        try check(model.motionReduced && Set(model.reminders.map(\.id)).isSuperset(of: [receipt, secondReceipt])
                  && secondReceipt != receipt && model.microTimerTasks.count == 1
                  && model.compactAttention(for: timerTool)?.eventID == secondReceipt && model.compactAttention(for: notes) == nil,
                  "Two countdowns keep distinct alarms and reuse the same outline with Reduce Motion")
        model.acknowledgeTimerFromTool(id)
        model.acknowledgeTimerFromTool(sibling)
        panel.orderOut(nil)
        try check(!focus.tookFocus,
                  "Capsule motion checks preserve desktop focus")
        checks += try await idleCapsule()
        checks += try await parkedCapsule()
        checks += try await EdgeStripCheck.run()
        checks += try await AttachedCardSizeCheck.run()
        return checks
    }

    private static func parkedCapsule() async throws -> [String] {
        var checks: [String] = []
        func check(_ ok: Bool, _ label: String) throws {
            try StateMachineCheck.require(ok, label, &checks)
        }
        let suite = "orvlet-parking-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let focus = BackgroundFocusCheck()
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.settings.capsuleMode = .floating
        model.persistHistory = false
        model.settings.reduceMotion = true
        model.settings.compactLayout = .vertical
        model.settings.autoAdapt = false
        model.sideTasks = [SideTask(kind: .workspace, title: "Moonlight")]
        model.pointerChanged(true)

        func screen(_ id: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> PresentationDisplay {
            let frame = NSRect(x: x, y: y, width: w, height: h)
            return PresentationDisplay(frame: frame, visible: frame.insetBy(dx: 10, dy: 26), identifier: id)
        }
        if let real = PresentationDisplay.connected.first {
            try check(real.identifier != nil && PresentationDisplay.connected.first == real,
                      "The active macOS display provides a consistent identifier across independent queries")
        }
        let laptop = screen("laptop", -16000, -16000, 1280, 900)
        let external = screen("external", -17800, -16000, 1800, 1024)
        var screens = [laptop, external]
        let old = NSRect(origin: NSPoint(x: laptop.frame.minX + 173, y: laptop.frame.minY + 117),
                         size: model.fullCompactSize)
        defaults.set(NSStringFromRect(old), forKey: "capsule.parkingFrame")
        let delegate = AppDelegate(model: model)
        delegate.capsuleDisplays = { screens }
        let panel = ShellPanel(contentRect: delegate.restoredCompactFrame(), styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        let host = NSHostingView(rootView: ContentView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        delegate.panel = panel
        panel.delegate = delegate
        panel.onMoveInteraction = { [weak delegate] in delegate?.windowMoveChanged($0) }
        model.onResize = { [weak delegate] size in delegate?.resize(to: size) }
        delegate.resize(to: model.windowSize)
        panel.orderBack(nil)
        defer {
            model.onResize = nil
            panel.orderOut(nil)
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
        }
        try await Task.sleep(for: .milliseconds(130))
        try check(panel.frame == old, "An existing parking frame survives upgrading to display-aware placement")
        let drop = NSRect(origin: NSPoint(x: external.frame.maxX - 400, y: external.frame.maxY - 220), size: old.size)
        panel.setFrameOrigin(drop.origin)
        try await Task.sleep(for: .milliseconds(40))
        try check(panel.frame == old && model.shellLayout.compact == old &&
                  defaults.string(forKey: "capsule.parkingFrame") == NSStringFromRect(old),
                  "A system move outside a drag cannot relocate the capsule or change its saved position")
        host.layoutSubtreeIfNeeded()
        let grip = model.floatingStrip.grip
        let point = NSPoint(x: grip.midX, y: host.isFlipped ? grip.midY : host.bounds.height - grip.midY)
        guard let drag = host.hitTest(host.convert(point, to: host.superview)) as? WindowDragArea.DragView,
              drag.allowsWindowDrag, drag.onOutsideDrop == nil else { throw AppError.message("Missing capsule grip") }
        let start = host.convert(point, to: nil)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        drag.mouseDown(with: event(.leftMouseDown, start))
        drag.mouseDragged(with: event(.leftMouseDragged, NSPoint(x: start.x + drop.minX - old.minX,
                                                                  y: start.y + drop.minY - old.minY)))
        model.pointerChanged(false)
        drag.mouseUp(with: event(.leftMouseUp, start))
        try check(panel.frame == drop && model.shellLayout.compact == drop &&
                  defaults.string(forKey: "capsule.parkingFrame") == NSStringFromRect(drop),
                  "Dragging the rendered grip to a second display changes the saved position")
        try await Task.sleep(for: .milliseconds(600))
        try check(!model.stackDimmed && model.compactSourceFrames[nil] != nil && panel.frame == drop,
                  "Releasing on the floating grip overrides a stale exit from the previous position")
        let saved = defaults.data(forKey: "capsule.parkingDisplay")
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-parked-capsule.png")
        model.testPointerDisplay = laptop
        delegate.showPet()
        delegate.resize(to: model.windowSize)
        try check(panel.frame == drop, "Revealing from a different display keeps the exact manual drop")
        let task = SideTask(kind: .workspace, title: "Field notes")
        model.sideTasks.append(task)
        delegate.resize(to: model.windowSize)
        let grown = panel.frame
        model.sideTasks.removeLast()
        delegate.resize(to: model.windowSize)
        try check(grown.height > drop.height && grown.maxY == drop.maxY && grown.maxX == drop.maxX && panel.frame == drop,
                  "The task list grows inward and returns to the same screen coordinates without drift")

        screens = [laptop]
        delegate.refreshCapsuleDisplay()
        let temporary = panel.frame
        let unplugged = AppDelegate(model: AppModel(defaults: defaults))
        unplugged.model.settings.capsuleMode = .floating
        unplugged.capsuleDisplays = { screens }
        try check(laptop.visible.contains(unplugged.restoredCompactFrame()) &&
                  defaults.data(forKey: "capsule.parkingDisplay") == saved,
                  "Starting while disconnected leaves the preferred display intact")
        panel.moveInteraction(true)
        panel.moveInteraction(false)
        try check(laptop.visible.contains(temporary) && saved != nil && defaults.data(forKey: "capsule.parkingDisplay") == saved,
                  "Disconnecting uses a reachable temporary position and a click cannot adopt it")
        let rearranged = screen("external", -14720, -15500, 1400, 900)
        let replacement = screen("replacement", -17800, -16000, 1800, 1024)
        screens = [replacement, laptop, rearranged]
        delegate.refreshCapsuleDisplay()
        let expected = NSRect(x: rearranged.frame.maxX - 400, y: rearranged.frame.maxY - 220,
                              width: drop.width, height: drop.height)
        try check(panel.frame == expected && model.shellLayout.compact == expected,
                  "Reconnection tracks the same physical display after rearrangement and resolution changes")
        let restarted = AppDelegate(model: AppModel(defaults: defaults))
        restarted.model.settings.capsuleMode = .floating
        restarted.model.sideTasks = model.sideTasks
        restarted.model.settings.compactLayout = .vertical
        restarted.capsuleDisplays = { screens }
        try check(restarted.restoredCompactFrame() == expected,
                  "Relaunching ignores a different monitor occupying the old desktop coordinates")
        screens = [laptop]
        delegate.refreshCapsuleDisplay()
        panel.moveInteraction(true)
        panel.setFrameOrigin(old.origin)
        panel.moveInteraction(false)
        screens = [external, laptop]
        delegate.refreshCapsuleDisplay()
        try check(panel.frame == old && restarted.restoredCompactFrame() == old && !focus.tookFocus,
                  "Dragging while disconnected takes precedence when the original display returns without taking focus")
        return checks
    }

    private static func idleCapsule() async throws -> [String] {
        var checks: [String] = []
        let suite = "orvlet-idle-capsule-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.settings.capsuleMode = .floating
        model.settings.reduceMotion = true
        model.settings.appearance = .light
        model.settings.autoAdapt = false
        let note = SideTask(kind: .workspace, title: "Moonlight")
        model.sideTasks = [note]
        model.pointerChanged(true)
        let screen = NSRect(x: -16000, y: -16000, width: 1800, height: 1000)
        let delegate = AppDelegate(model: model)
        let display = PresentationDisplay(frame: screen, visible: screen, identifier: "desk")
        delegate.capsuleDisplays = { [display] }
        let panel = ShellPanel(contentRect: delegate.restoredCompactFrame(),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        delegate.panel = panel
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let host = NSHostingView(rootView: ContentView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        model.onResize = { [weak delegate] size in delegate?.resize(to: size, in: screen) }
        delegate.resize(to: model.windowSize, in: screen)
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }

        func checkDisplayedRow(_ expected: NSRect) throws {
            func marker(in view: NSView) -> NSView? {
                if view is TaskDragSourceMarker.Marker && view.identifier?.rawValue == note.id.uuidString { return view }
                return view.subviews.lazy.compactMap { marker(in: $0) }.first
            }
            host.layoutSubtreeIfNeeded()
            guard let row = marker(in: host) else { throw AppError.message("Missing rendered capsule") }
            let actual = panel.convertToScreen(row.convert(row.bounds, to: nil))
            guard abs(actual.minX - expected.minX) <= 1, abs(actual.minY - expected.minY) <= 1,
                  actual.size == expected.size else {
                throw AppError.message("Capsule moved: expected \(expected), rendered \(actual)")
            }
        }

        func checkRow(_ expected: NSRect, from start: ShellLayout, to end: ShellLayout) async throws {
            for progress in [0.2, 0.5, 0.8, 1.0] {
                let layout = end.transitioning(from: start, progress: progress)
                panel.setFrame(layout.frame, display: false)
                model.shellLayout = layout
                try await Task.sleep(for: .milliseconds(24))
                try checkDisplayedRow(expected)
                if progress == 0.5 && end.frame.width < start.frame.width {
                    let orientation = model.settings.compactLayout.rawValue
                    try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-idle-mid-" + orientation + ".png")
                }
            }
            checks.append("The rendered task stays anchored throughout the toolbar transition")
        }

        for orientation in [CompactLayout.vertical, .horizontal] {
            model.settings.compactLayout = orientation
            delegate.resize(to: model.windowSize, in: screen)
            try await Task.sleep(for: .milliseconds(100))
            let full = panel.frame
            let fullLayout = model.shellLayout
            guard let row = model.compactSourceFrames[note.id] else { throw AppError.message("Missing task control") }
            let taskFrame = NSRect(x: full.minX + row.minX, y: full.maxY - row.maxY,
                                   width: row.width, height: row.height)
            try checkDisplayedRow(taskFrame)
            model.pointerChanged(false)
            try await Task.sleep(for: .milliseconds(200))
            try StateMachineCheck.require(!model.stackDimmed, "Brief pointer exits keep the toolbar visible", &checks)
            try await Task.sleep(for: .milliseconds(440))
            let grip = fullLayout.compact.stripRect(model.floatingStrip.grip)
            try StateMachineCheck.require(model.stackDimmed && model.compactSourceFrames[nil] == nil
                                          && panel.frame == fullLayout.compact.stripRect(model.floatingStrip.idle)
                                          && panel.frame.contains(taskFrame)
                                          && panel.frame.contains(NSPoint(x: grip.midX, y: grip.midY)),
                                          "The idle \(orientation) window keeps the task and grip at their original positions", &checks)
            if orientation == .vertical {
                try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-idle-capsule.png")
            }
            let idleLayout = model.shellLayout
            try await checkRow(taskFrame, from: fullLayout, to: idleLayout)
            model.pointerChanged(true)
            try await Task.sleep(for: .milliseconds(90))
            try StateMachineCheck.require(panel.frame == full && model.compactSourceFrames[nil] != nil,
                                          "Pointer entry restores the toolbar and its full hit area", &checks)
            if orientation == .vertical {
                try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-hover-capsule.png")
            }
            try await checkRow(taskFrame, from: idleLayout, to: fullLayout)
            model.settings.reduceMotion = false
            if !model.motionReduced && CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
                model.pointerChanged(false)
                let deadline = Date().addingTimeInterval(2)
                while panel.frame.width > full.width - 3 && Date() < deadline {
                    try await Task.sleep(for: .milliseconds(8))
                }
                try StateMachineCheck.require(panel.frame.width > taskFrame.width && panel.frame.width < full.width,
                                              "The live toolbar can reverse before it finishes hiding", &checks)
                try checkDisplayedRow(taskFrame)
                model.pointerChanged(true)
                for _ in 0..<24 {
                    try await Task.sleep(for: .milliseconds(16))
                    try checkDisplayedRow(taskFrame)
                }
                try StateMachineCheck.require(panel.frame == full, "Re-entering restores the toolbar around the same task", &checks)
            }
            model.settings.reduceMotion = true
        }
        delegate.windowMoveChanged(true)
        panel.setFrameOrigin(NSPoint(x: screen.minX + 180, y: screen.minY + 125))
        delegate.windowMoveChanged(false)
        let parked = panel.frame
        model.selectTask(note.id, expanded: true)
        try await Task.sleep(for: .milliseconds(80))
        let restored = AppDelegate(model: AppModel(defaults: defaults))
        restored.model.settings.capsuleMode = .floating
        restored.model.settings.compactLayout = .horizontal
        restored.model.sideTasks = [note]
        restored.capsuleDisplays = { [display] }
        try StateMachineCheck.require(restored.restoredCompactFrame() == parked,
                                      "A fresh shell restores the moved capsule independently of the open card", &checks)
        model.collapse()
        model.sideTasks.append(SideTask(kind: .workspace, title: "Notes"))
        model.settings.compactTaskLimit = 2
        model.pointerChanged(false)
        try await Task.sleep(for: .milliseconds(650))
        try StateMachineCheck.require(model.compactSourceFrames.count == 2 && model.compactSourceFrames[nil] == nil,
                                      "Both tasks stay available in the idle stack", &checks)
        model.sideTasks = []
        try await Task.sleep(for: .milliseconds(100))
        try StateMachineCheck.require(panel.frame.size == NSSize(width: 48, height: 30),
                                      "An empty idle stack retains a small hover target", &checks)
        model.pointerChanged(true)
        try await Task.sleep(for: .milliseconds(90))
        try StateMachineCheck.require(model.compactSourceFrames[nil] != nil, "The empty capsule reveals Add on hover", &checks)
        let other = NSRect(x: 0, y: 0, width: 1024, height: 768)
        restored.capsuleDisplays = { [PresentationDisplay(frame: other, visible: other, identifier: "travel")] }
        try StateMachineCheck.require(other.contains(restored.restoredCompactFrame()),
                                      "A disconnected display leaves the restored capsule reachable", &checks)
        return checks
    }
}
#endif
