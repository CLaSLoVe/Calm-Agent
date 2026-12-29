#if DEBUG
import AppKit
import SwiftUI
import WebKit

@MainActor
enum FloatingTaskWindowsCheck {
    static func composer(_ model: AppModel) -> AppDelegate {
        let bounds = NSRect(x: -22000, y: -22000, width: 12000, height: 12000)
        let rail = NSRect(x: bounds.maxX - 144, y: bounds.maxY - 86, width: 136, height: 78)
        model.shellLayout = ShellLayout(frame: rail, compact: rail, content: .zero, edge: nil)
        let delegate = AppDelegate(model: model)
        let input = ShellPanel(contentRect: NSRect(x: bounds.midX, y: bounds.midY, width: 480, height: 54),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: CommandWindowView(model: model))
        host.sizingOptions = []
        input.contentView = host
        input.orderBack(nil)
        delegate.commandPanel = input
        model.commandPanelVisible = true
        model.onCommandResize = { [weak delegate] _ in delegate?.resizeCommandPanel(in: bounds) }
        model.onCommandPanel = { [weak delegate] visible, _ in
            if visible { delegate?.commandPanel?.orderBack(nil) }
            else { delegate?.showCommandPanel(false, restoreFocus: false) }
        }
        return delegate
    }

    static func checkLanding(verify: (Bool, String) throws -> Void) async throws {
        let suite = "orvlet-landing-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.settings.capsuleMode = .floating
        model.isLiveTest = true
        model.persistHistory = false
        model.predictionEngine.enabled = false
        model.settings.reduceMotion = false
        let delegate = composer(model)
        let input = delegate.commandPanel!
        let origin = input.frame
        let windows = model.floatingWindows
        defer {
            input.orderOut(nil)
            model.cancelDialogue()
            for id in model.detachedIDs { model.removePresentation(id) }
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
        }
        let existing = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        func newPanels() -> [NSWindow] {
            NSApp.windows.filter { $0 is NSPanel && $0.isVisible && !existing.contains(ObjectIdentifier($0)) }
        }
        model.command = "新建便签"
        var choosing = false
        model.commandUnderstandingCheck = { _ in
            choosing = true
            try await Task.sleep(for: .seconds(5))
            return #"{"action":"everyday","operation":"note"}"#
        }
        model.sendCommand()
        for _ in 0..<100 where !choosing { try await Task.sleep(for: .milliseconds(10)) }
        var stationary = true
        for _ in 0..<32 {
            try await Task.sleep(for: .milliseconds(16))
            if input.frame != origin || !newPanels().isEmpty { stationary = false }
        }
        try verify(choosing && stationary && !input.isVisible && model.commandParked &&
                   model.command == "新建便签" && model.sideTasks.isEmpty,
                   "A slow card decision continues without a blocking input or a placeholder")
        model.selectChat(true)
        try verify(input.isVisible && model.commandThinking && model.command == "新建便签",
                   "The shortcut recalls a pending decision for cancellation")
        let cancelled = model.dialogueJob
        model.cancelDialogue()
        await cancelled?.value
        try verify(input.isVisible && input.frame == origin && model.command == "新建便签" &&
                   !model.commandThinking && model.sideTasks.isEmpty && newPanels().isEmpty,
                   "Cancel leaves the original editable draft and no pending task window")

        model.commandUnderstandingCheck = { _ in #"{"action":"everyday","operation":"note"}"# }
        model.sendCommand()
        await model.dialogueJob?.value
        guard let note = model.sideTasks.first, note.taskSurface?.markup.program?.valueKey == "summary" && note.taskSurface?.state["body"] == "",
              let panel = windows.panel(for: note.id) else { throw AppError.message("Missing delivered note") }
        let finalFrame = panel.frame
        try verify(finalFrame.width >= 300 && finalFrame.maxX == -10008 &&
                   !finalFrame.intersects(model.shellLayout.frame) && !model.commandPanelVisible,
                   "A fast response opens at card size on a clear edge as the composer dismisses")
        let initialOpacity = panel.alphaValue
        var opacity = initialOpacity
        var fixedFade = model.motionReduced || opacity < 1
        var drift: String?
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(12))
            let extraPanel = newPanels().contains(where: { $0 !== panel })
            if panel.frame != finalFrame || panel.alphaValue < opacity || input.frame != origin || extraPanel {
                fixedFade = false
                if drift == nil {
                    drift = "frame \(finalFrame) -> \(panel.frame), opacity \(opacity) -> \(panel.alphaValue), input moved \(input.frame != origin), extra panel \(extraPanel)"
                }
            }
            opacity = panel.alphaValue
        }
        let landed = fixedFade && panel.isVisible && opacity == 1 && !panel.ignoresMouseEvents && !input.isVisible
        let detail = drift ?? "opacity \(initialOpacity) -> \(opacity), visible \(panel.isVisible), ignores clicks \(panel.ignoresMouseEvents), input visible \(input.isVisible)"
        try verify(landed, "Only the final card fades in, without moving, resizing or leaving a loading window" +
                   (landed ? "" : " (\(detail))"))
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-delivered-note.png")

        model.settings.reduceMotion = true
        let notes = ["Tea", "Coffee"].map { title in
            var task = SideTask(kind: .result, title: title)
            task.scratchpad = .note(title)
            return task
        }
        model.sideTasks.append(contentsOf: notes)
        var occupied = [model.shellLayout.frame, finalFrame]
        for task in notes.reversed() {
            model.presentNewTask(task.id, request: task.title)
            guard let card = windows.panel(for: task.id) else { throw AppError.message("Missing concurrent note") }
            try verify(card.isVisible && card.alphaValue == 1 && !card.ignoresMouseEvents &&
                       !occupied.contains(where: { $0.intersects(card.frame) }),
                       task.title + " appears immediately in a free slot when concurrent results finish out of order")
            occupied.append(card.frame)
        }
    }

    static func checkPointerDisplays(verify: (Bool, String) throws -> Void) async throws {
        let suite = "orvlet-displays-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.settings.capsuleMode = .floating
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.reduceMotion = true
        model.predictionEngine.enabled = false
        let left = PresentationDisplay(frame: NSRect(x: -20500, y: -19000, width: 1500, height: 940),
            visible: NSRect(x: -20440, y: -19000, width: 1440, height: 908))
        let right = PresentationDisplay(frame: NSRect(x: -19000, y: -19000, width: 1200, height: 800),
            visible: NSRect(x: -19000, y: -18950, width: 1200, height: 725))
        let top = PresentationDisplay(frame: NSRect(x: -19000, y: -18200, width: 800, height: 1080),
            visible: NSRect(x: -19000, y: -18200, width: 800, height: 1054))
        let displays = [left, right, top]
        let dragged = NSRect(x: right.visible.minX + 28, y: right.visible.minY + 40, width: 136, height: 44)
        let projected = CapsuleParking(frame: dragged, on: right).anchor(on: top, size: dragged.size)
        try verify(top.visible.contains(projected) && projected.midX < top.visible.midX && projected.midY < top.visible.midY,
            "A manually parked lower-left capsule keeps its corner on a portrait display")
        try verify(PresentationDisplay.at(NSPoint(x: left.frame.minX + 1, y: left.frame.midY), in: displays)?.visible == left.visible &&
            PresentationDisplay.at(NSPoint(x: top.frame.midX, y: top.frame.maxY - 2), in: displays)?.visible == top.visible,
            "The pointer over a side Dock or upper display menu bar selects the whole display")
        let delegate = composer(model)
        let input = delegate.commandPanel!
        let rail = right.defaultAnchor(NSSize(width: 136, height: 78))
        model.shellLayout = ShellLayout.place(anchor: rail, content: nil, orientation: .vertical, screen: right.visible)
        delegate.panel = ShellPanel(contentRect: rail, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        delegate.panel.orderBack(nil)
        model.onCommandResize = nil
        defer {
            input.orderOut(nil)
            delegate.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
        }
        delegate.placeCommandPanel(on: right, fresh: true)
        model.command = "跨屏草稿"
        model.testPointerDisplay = left
        delegate.shortcut.receive(pressed: true)
        delegate.shortcut.receive(pressed: false)
        try verify(model.commandPanelVisible && model.command == "跨屏草稿" && left.visible.contains(input.frame) &&
            model.shellLayout.compact == rail && delegate.panel.frame == rail && abs(input.frame.midX - left.visible.midX) < 1,
            "A cross-display shortcut moves the editor with its draft and leaves the capsule exactly where it was")
        let original = input.frame
        delegate.placeCommandPanel(on: left)
        try verify(input.frame == original, "Reusing the editor on the same display preserves its position")
        delegate.shortcut.receive(pressed: true)
        delegate.shortcut.receive(pressed: false)
        try verify(!model.commandPanelVisible, "The same-screen shortcut still dismisses the command bar")
        model.testPointerDisplay = top
        delegate.placeCommandPanel(on: top)
        delegate.showPet()
        try verify(top.visible.contains(input.frame) && model.shellLayout.compact == rail && delegate.panel.frame == rail,
            "Reusing the editor above and revealing the capsule preserve the original rail")
        func present(_ title: String, at display: PresentationDisplay) throws -> NSPanel {
            model.testPointerDisplay = display
            var note = SideTask(kind: .result, title: title)
            note.scratchpad = .note(title)
            model.sideTasks.append(note)
            model.requestedLocations[note.id] = .window
            model.presentNewTask(note.id, request: title)
            guard let window = model.floatingWindows.panel(for: note.id) else { throw AppError.message("Missing display test card") }
            return window
        }
        let first = try present("First", at: left)
        let before = first.frame
        try verify(model.shellLayout.compact == rail && delegate.panel.frame == rail,
            "An independent result on the pointer display leaves the unpinned capsule in place")
        model.pinned = true
        model.collapsed = false
        let parked = model.shellLayout.compact
        let second = try present("Second", at: top)
        try verify(left.visible.contains(before) && top.visible.contains(second.frame) && first.frame == before &&
            model.shellLayout.compact == parked, "New cards use the pointer display even when the rail and an earlier card stay pinned elsewhere")
        let third = try present("Third", at: top)
        try verify(top.visible.contains(third.frame) && !second.frame.intersects(third.frame),
            "Concurrent results find free space within the pointer display")
        try verify(defaults.string(forKey: "capsule.parkingFrame") == nil,
            "Automatic display changes never overwrite a manually saved parking position")
        try await SideScreenCheck.snapshot(second, path: "/tmp/orvlet-display-result.png")
    }

    static func checkDirectPlacement(verify: (Bool, String) throws -> Void) async throws {
        let suite = "orvlet-edge-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.settings.capsuleMode = .floating
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.reduceMotion = false
        model.settings.appearance = .light
        defer {
            for id in model.detachedIDs { model.removePresentation(id) }
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
        }
        let bounds = NSRect(x: -22000, y: -22000, width: 12000, height: 12000)
        let rail = NSRect(x: bounds.maxX - 144, y: bounds.maxY - 86, width: 136, height: 78)
        model.shellLayout = ShellLayout.place(anchor: rail, content: NSSize(width: 320, height: 241),
            orientation: .vertical, screen: bounds)
        let reserved = NSRect(x: bounds.maxX - 430, y: bounds.maxY - 405, width: 420, height: 140)
        model.reservedWindowFrames = { [reserved] }
        var attached = SideTask(kind: .result, title: "Pinned")
        attached.scratchpad = .note("Keep this open")
        model.sideTasks = [attached]
        model.selectedTaskID = attached.id
        model.collapsed = false
        model.pinned = true
        let run = RequestRun(model: model, forceNewTask: true)
        let pending = SideTask(kind: .result, title: "Preparing")
        run.context = TaskRequestContext(input: "Prepare", receivedAt: Date(), startPolicy: model.settings.taskStartPolicy,
            previousTasks: [attached.id], messageID: UUID(), placeholderID: pending.id)
        model.commandRuns = [run]
        model.sideTasks.append(pending)
        try verify(model.ambientTasks.map(\.id) == [attached.id], "A pending new task never takes a capsule slot")
        model.sideTasks.removeLast()
        model.commandRuns = []

        var occupied = [reserved, model.shellLayout.frame]
        var panels: [NSPanel] = []
        for title in ["Green tea", "Coffee", "Lunch"] {
            var note = SideTask(kind: .result, title: title)
            note.scratchpad = .note(title)
            model.sideTasks.append(note)
            model.presentNewTask(note.id, request: title)
            guard let panel = model.floatingWindows.panel(for: note.id) else { throw AppError.message("Missing edge card") }
            let frame = panel.frame
            try verify(panel.isVisible && !panel.isKeyWindow && bounds.contains(frame) && frame.maxX == bounds.maxX - 8 &&
                !occupied.contains(where: { $0.insetBy(dx: -10, dy: -10).intersects(frame) }) &&
                !model.ambientTasks.contains(where: { $0.id == note.id }),
                title + " opens immediately at the free screen edge without covering another card")
            occupied.append(frame)
            panels.append(panel)
        }
        try await Task.sleep(for: .milliseconds(240))
        try verify(panels.map(\.frame) == Array(occupied.suffix(3)) && model.pinned && model.selectedTaskID == attached.id,
                   "New cards stay at their first frame and leave the pinned card in place")
        try await SideScreenCheck.snapshot(panels[0], path: "/tmp/orvlet-edge-card.png")

        let small = NSRect(x: -1400, y: 70, width: 960, height: 630)
        let fullSide = NSRect(x: small.maxX - 360, y: small.minY, width: 360, height: small.height)
        let size = NSSize(width: 332, height: 210)
        let opposite = FloatingTaskWindows.edgeFrame(size: size, near: fullSide, in: small, avoiding: [fullSide])
        let full = FloatingTaskWindows.edgeFrame(size: size, near: fullSide, in: small, avoiding: [small])
        try verify(opposite?.minX == small.minX + 8 && full == nil,
                   "A full edge moves the next card to the other side, and a full screen rejects overlap")
    }

    private static func rect(_ panel: NSPanel, _ name: String) -> CGRect? {
        guard let host = panel.contentView, let node = DebugHarness.accessibleElement(name, in: host),
              node.responds(to: NSSelectorFromString("accessibilityFrame")) else { return nil }
        return (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
    }

    private static func press(_ panel: NSPanel, _ name: String) async throws {
        let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard let host = panel.contentView, let button = DebugHarness.accessibleElement(name, in: host),
              button.responds(to: action) else { throw AppError.message("Missing control " + name) }
        _ = button.perform(action)
        try await Task.sleep(for: .milliseconds(100))
    }

    private static func deleteEvent(in panel: NSPanel, code: UInt16 = 51, held: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
            characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: held, keyCode: code)!
    }

    /// Drive the card's own tracking area without moving the desktop pointer.
    static func hover(_ panel: NSPanel, _ inside: Bool, flags: NSEvent.ModifierFlags = []) throws {
        func area(in view: NSView) -> CardModifierTracker.Area? {
            if let tracker = view as? CardModifierTracker.Area { return tracker }
            for child in view.subviews { if let tracker = area(in: child) { return tracker } }
            return nil
        }
        guard let host = panel.contentView, let tracker = area(in: host),
              tracker.trackingAreas.contains(where: { ($0.owner as? NSView) === tracker }),
              tracker.bounds.width > 100, tracker.bounds.height > 30,
              let event = NSEvent.enterExitEvent(with: inside ? .mouseEntered : .mouseExited,
                location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, trackingNumber: 1, userData: nil)
        else { throw AppError.message("Missing card pointer area in " + panel.title) }
        if inside { tracker.mouseEntered(with: event) } else { tracker.mouseExited(with: event) }
    }

    private static func modifiers(_ flags: NSEvent.ModifierFlags, in panel: NSPanel, wait: Int = 230) async throws {
        let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: flags.contains(.shift) ? 56 : 55)!
        NSApp.postEvent(event, atStart: false)
        try await Task.sleep(for: .milliseconds(wait))
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    private static func clickCorner(_ panel: NSPanel, _ name: String, flags: NSEvent.ModifierFlags) async throws {
        guard let frame = rect(panel, name), panel.frame.contains(frame) else { throw AppError.message("Missing corner " + name) }
        let point = panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
        }
        // Date the down before the up even though AppKit needs the up queued for its tracking loop.
        let down = event(.leftMouseDown)
        let up = event(.leftMouseUp)
        NSApp.postEvent(up, atStart: true)
        panel.sendEvent(down)
        try await Task.sleep(for: .milliseconds(180))
    }

    private static func dragLockedTitle(_ panel: NSPanel, release: NSEvent.ModifierFlags) throws -> Bool {
        guard let host = panel.contentView else { throw PipelineFailure.presentation }
        let point = NSPoint(x: 80, y: host.isFlipped ? 16 : host.bounds.height - 16)
        guard let title = host.hitTest(host.convert(point, to: host.superview)) as? WindowDragArea.DragView
        else { throw AppError.message("Missing draggable card title") }
        let start = host.convert(point, to: nil)
        let end = NSPoint(x: panel.frame.width + 90, y: start.y)
        func send(_ type: NSEvent.EventType, _ location: NSPoint, _ flags: NSEvent.ModifierFlags) {
            panel.sendEvent(NSEvent.mouseEvent(with: type, location: location, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
        send(.leftMouseDown, start, [.command, .shift])
        send(.leftMouseDragged, end, [.command, .shift])
        let closing = title.closeArmed
        send(.leftMouseUp, end, release)
        return closing
    }

    private static func checkCardShortcuts(_ panel: NSPanel, web: WKWebView, model: AppModel, id: UUID,
                                           checks: inout [String]) async throws {
        // Keep copy and paste entirely inside the test card. Never use the desktop pasteboard.
        _ = try await web.evaluateJavaScript("""
            (() => {
              const field = document.createElement('input');
              field.id = 'shortcut-field'; field.value = 'Violet ';
              document.querySelector('main').prepend(field);
              let clipboard = '';
              field.addEventListener('keydown', e => {
                if (!e.metaKey) return;
                e.preventDefault();
                if (e.key.toLowerCase() === 'c') {
                  clipboard = field.value.substring(field.selectionStart, field.selectionEnd);
                  field.setSelectionRange(field.value.length, field.value.length);
                }
                if (e.key.toLowerCase() === 'v') field.setRangeText(clipboard, field.selectionStart, field.selectionEnd, 'end');
                if (e.shiftKey && e.key.toLowerCase() === 'k') field.dataset.shift = 'yes';
              });
              field.focus(); field.setSelectionRange(0, 6);
            })()
            """)
        panel.makeFirstResponder(web)
        let responder = panel.firstResponder
        try hover(panel, true)
        try await GoalProtocolCheck.waitFor { rect(panel,"floating-return") != nil }
        let original = rect(panel, "floating-return")
        try StateMachineCheck.require(!CardDeleteKey.matches(deleteEvent(in: panel), in: panel),
            "Delete in the focused WebKit editor stays with the document", &checks)
        try await modifiers(.command, in: panel)
        try StateMachineCheck.require(original != nil && rect(panel, "floating-close") == original
            && panel.firstResponder === responder, "Command changes the floating controls and keeps focus in the card", &checks)
        try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-card-close.png"))
        try CardAppProbe.press(web, key: "c", code: 8, flags: .command)
        try CardAppProbe.press(web, key: "v", code: 9, flags: .command)
        try await modifiers([.command, .shift], in: panel)
        try StateMachineCheck.require(rect(panel, "floating-trash") == original && panel.firstResponder === responder,
            "Command-Shift changes the same button to Trash without changing first responder", &checks)
        try CardAppProbe.press(web, key: "k", code: 40, flags: [.command, .shift])
        try await GoalProtocolCheck.waitFor {
            try await web.evaluateJavaScript("""
                document.activeElement.id === 'shortcut-field' && document.activeElement.value === 'Violet Violet'
                    && document.activeElement.dataset.shift === 'yes'
                """) as? Bool == true
        }
        try StateMachineCheck.require(model.pendingCardTrash.isEmpty && model.detachedIDs.contains(id)
            && model.work.view(id)?.closed != true, "WebKit receives Command-C, Command-V and Command-Shift-K without closing or deleting", &checks)
        try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-card-trash.png"))
        let placement = panel.frame
        let minimum = panel.contentMinSize
        let previous = model.shellLayout
        let resize = model.onResize
        let origin = NSPoint(x: -17200, y: -15800)
        let strip = NSPanel(contentRect: NSRect(origin: origin, size: model.fullCompactSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        func layout() {
            let frame = NSRect(origin: origin, size: model.fullCompactSize)
            model.shellLayout = ShellLayout(frame: frame, compact: frame, content: .zero, edge: nil)
            strip.setFrame(frame, display: true)
        }
        let host = NSHostingView(rootView: ContentView(model: model))
        host.sizingOptions = []
        strip.contentView = host
        layout()
        strip.orderBack(nil)
        model.onResize = { _ in layout() }
        model.settings.reduceMotion = false
        defer {
            strip.orderOut(nil)
            strip.contentView = nil
            model.settings.reduceMotion = true
            model.onResize = resize
            model.shellLayout = previous
        }
        let undo = "capsule-trash-undo-" + id.uuidString
        try await clickCorner(panel, "floating-trash", flags: [.command, .shift])
        if !model.motionReduced {
            let mid = panel.frame
            try StateMachineCheck.require(panel.ignoresMouseEvents && panel.isVisible && mid.width < placement.width
                && mid.height < placement.height && mid.midX < placement.midX && mid.midX > strip.frame.midX
                && model.pendingCardTrash[id]?.deadline == nil && model.ambientTasks.contains(where: { $0.id == id }),
                "The live card shrinks toward Ferrila's strip before the three-second clock starts", &checks)
            try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-card-fold.png"))
        }
        try await GoalProtocolCheck.waitFor { model.pendingCardTrash[id]?.deadline != nil }
        guard let button = rect(strip, undo), let deadline = model.pendingCardTrash[id]?.deadline else {
            throw AppError.message("Missing Undo in Ferrila's strip")
        }
        let target = model.capsuleTarget(for: id)
        try StateMachineCheck.require(!panel.isVisible && strip.frame.contains(button) && !placement.intersects(button)
            && abs(button.midX - target.midX) < 2 && abs(button.midY - target.midY) < 2
            && deadline.timeIntervalSinceNow > 2.65 && model.pendingCardTrash[id]?.owner == id,
            "The original task row in the main strip is the landing point and gives a full undo interval", &checks)
        try await modifiers([], in: strip)
        try await GenerativeLatencyCheck.capture(strip, to: URL(fileURLWithPath: "/tmp/orvlet-card-undo.png"))
        try await press(strip, undo)
        let value = try await web.evaluateJavaScript("document.querySelector('#shortcut-field').value") as? String
        try StateMachineCheck.require(model.pendingCardTrash.isEmpty && !model.ambientTasks.contains(where: { $0.id == id }) && panel.isVisible
            && model.floatingWindows.panel(for: id) === panel && placement == panel.frame && value == "Violet Violet"
            && minimum != .zero && panel.contentMinSize == minimum,
            "Undo brings back the same window, placement and live WebKit input", &checks)
        try StateMachineCheck.require(rect(panel, "floating-return") != nil && !panel.ignoresMouseEvents,
            "Releasing the modifiers restores Collapse after undo", &checks)
    }

    private static func checkTimerDrag(_ model: AppModel, shell: ShellPanel, entries: [UUID],
                                       checks: inout [String]) async throws {
        guard let tool = model.timerTool else { throw AppError.message("Missing Timer capsule") }
        let screen = NSRect(x: -18000, y: -18000, width: 5000, height: 5000)
        let home = model.shellLayout
        let host = NSHostingView(rootView: ContentView(model: model))
        host.sizingOptions = []
        shell.contentView = host
        shell.orderBack(nil)
        defer {
            shell.orderOut(nil)
            shell.contentView = nil
            model.floatingWindows.reset()
        }
        let controls = entries.map { "timer-toggle-" + $0.uuidString } + ["timer-start", "timer-preset-25"]
        func hasCard(_ panel: NSPanel) -> Bool {
            controls.allSatisfy { name in
                guard let frame = rect(panel, name) else { return false }
                return !frame.isEmpty && panel.frame.contains(frame)
            }
        }
        model.toggleTaskPresentation(tool.id)
        model.shellLayout = ShellLayout.place(anchor: home.compact, content: model.shellContentSize,
            orientation: .vertical, screen: screen, edge: .left)
        shell.setFrame(model.shellLayout.frame, display: true)
        try await Task.sleep(for: .milliseconds(220))
        try await SideScreenCheck.snapshot(shell, path: "/tmp/orvlet-timer-attached.png")
        try StateMachineCheck.require(hasCard(shell), "Opening Timer shows both countdowns, presets and editor", &checks)
        try await press(shell, "timer-preset-25")
        model.collapse()
        model.shellLayout = home
        shell.setFrame(home.frame, display: true)
        try await Task.sleep(for: .milliseconds(160))
        func handle(_ view: NSView) -> WindowDragArea.DragView? {
            if let drag = view as? WindowDragArea.DragView, drag.identifier?.rawValue == tool.id.uuidString,
               drag.onOutsideDrop != nil, drag.bounds.width > 45 { return drag }
            return view.subviews.lazy.compactMap { handle($0) }.first
        }
        guard let drag = handle(host) else { throw AppError.message("Missing Timer capsule drag handle") }
        let start = drag.convert(NSPoint(x: drag.bounds.midX, y: drag.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType, dx: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x + dx, y: start.y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: shell.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        drag.mouseDown(with: event(.leftMouseDown, dx: 0))
        drag.mouseDragged(with: event(.leftMouseDragged, dx: 260))
        drag.mouseUp(with: event(.leftMouseUp, dx: 260))
        try await Task.sleep(for: .milliseconds(220))
        guard let panel = model.floatingWindows.panel(for: tool.id) else { throw AppError.message("Lost Timer after drop") }
        try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-timer-detached.png"))
        guard let content = panel.contentView, let duration = DebugHarness.accessibleElement("timer-duration", in: content),
              duration.responds(to: NSSelectorFromString("accessibilityValue")) else {
            throw AppError.message("Missing duration after dragging Timer")
        }
        try StateMachineCheck.require(hasCard(panel) && model.orderedTasks.allSatisfy { $0.kind != .timer } &&
            duration.value(forKey: "accessibilityValue") as? String == "25",
            "Dragging the Timer capsule moves both rows and the 25-minute draft together", &checks)
        try hover(panel, true)
        try await GoalProtocolCheck.waitFor { rect(panel,"floating-return") != nil }
        try await press(panel, "floating-return")
        try StateMachineCheck.require(model.orderedTasks.filter { $0.kind == .timer }.map(\.id) == [tool.id] &&
            Set(model.attachedTimerEntries.map(\.id)) == Set(entries) && model.floatingWindows.panel(for: tool.id) == nil,
            "Returning the card restores one Timer capsule with both entries", &checks)
    }

    private static func checkEditPosition(_ model: AppModel, view: WorkView, checks: inout [String]) async throws {
        let panel = NSPanel(contentRect:NSRect(x:-22000,y:-22000,width:300,height:140),
                            styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let web = WKWebView(frame:NSRect(x:0,y:0,width:300,height:140))
        panel.contentView = web
        defer { panel.contentView = nil }
        let mount = ProjectSurface.Mount(web,id:view.id) { true }
        model.projectMounts.add(mount)
        defer { model.projectMounts.remove(mount) }
        let html = "<input data-field='draft' value='kept'><main style='height:1800px'></main>"
        web.loadHTMLString(html,baseURL:nil)
        try await GoalProtocolCheck.waitFor { !web.isLoading }
        _ = try await web.evaluateJavaScript("window.scrollTo(0,360)")
        guard let saved = await CardAppSession.EditPosition.capture(model,view:view) else { throw PipelineFailure.execution }
        web.loadHTMLString(html + "<p>New version</p>",baseURL:nil)
        try await GoalProtocolCheck.waitFor { !web.isLoading }
        saved.apply(to:web,selected:UUID())
        let unchanged = try await web.evaluateJavaScript("scrollY") as? Int
        saved.apply(to:web,selected:view.selected)
        try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("scrollY") as? Int == 360 }
        try StateMachineCheck.require(unchanged == 0 && !panel.isKeyWindow,
            "A replaced card restores scroll only for its own project without activating a window", &checks)
    }

    private static func titleSequence(_ checks: inout [String]) async throws {
        let trial = FreshExperiment(), model = trial.model
        model.isLiveTest = true
        model.settings.reduceMotion = false
        let windows = model.floatingWindows
        defer {
            for id in model.detachedIDs { windows.dismiss(id, returning:false) }
            trial.finish()
        }
        func note(_ title: String, _ x: CGFloat) throws -> NSPanel {
            var task = SideTask(kind:.result, title:title)
            task.scratchpad = .note(title)
            model.sideTasks.append(task)
            model.detachedIDs.insert(task.id)
            guard windows.show(task.id, at:NSPoint(x:x,y:-16700)), let panel = windows.panel(for: task.id) else {
                throw PipelineFailure.presentation
            }
            return panel
        }
        let first = try note("Orchard", -17700)
        let next = try note("Posters", -17100)
        let last = try note("Sketches", -16500)
        let frame = last.frame
        try await Task.sleep(for:.milliseconds(250))
        try hover(last, true)
        try await GoalProtocolCheck.waitFor { rect(last, "floating-return") != nil }
        try hover(last, false)
        try await Task.sleep(for:.milliseconds(310))
        try StateMachineCheck.require(rect(last,"floating-return") != nil, "A short pointer exit keeps the title bar", &checks)
        try hover(last, true)
        try await Task.sleep(for:.milliseconds(310))
        try StateMachineCheck.require(rect(last,"floating-return") != nil, "Returning cancels the pending hide", &checks)
        try hover(last, false)
        try await Task.sleep(for:.milliseconds(730))
        try StateMachineCheck.require(rect(last,"card-more") == nil && last.frame == frame,
            "A half-second away hides the entire title bar without resizing", &checks)
        try hover(first, true)
        try await modifiers(.command, in:first)
        try StateMachineCheck.require(rect(first,"floating-close") != nil && rect(next,"card-more") == nil,
            "Command on one card never awakens another hidden title", &checks)
        try await clickCorner(first,"floating-close",flags:.command)
        try StateMachineCheck.require(!first.isVisible && rect(next,"floating-close") != nil &&
            rect(last,"floating-close") != nil && rect(last,"floating-pin") == nil,
            "Only a completed Command close exposes the remaining close buttons", &checks)
        try hover(next,true,flags:.command)
        try await clickCorner(next,"floating-close",flags:.command)
        try StateMachineCheck.require(!next.isVisible && rect(last,"floating-close") != nil && last.frame == frame,
            "A second close works without releasing Command", &checks)
        try await modifiers([], in:last)
        try await modifiers(.command, in:last)
        try StateMachineCheck.require(rect(last,"card-more") == nil && last.isVisible && last.frame == frame,
            "Releasing Command ends consecutive closing, and pressing it again does not restart it", &checks)
        try await modifiers([], in:last)
    }

    private static func filledEditor(_ checks: inout [String]) async throws {
        let trial = FreshExperiment(), model = trial.model, id = UUID()
        model.isLiveTest = true
        model.settings.reduceMotion = true
        model.settings.appearance = .light
        let windows = model.floatingWindows
        defer { windows.dismiss(id, returning:false); trial.finish() }
        guard let project = InstalledProject.catalog.first(where: { $0.key == "note" }) else { throw PipelineFailure.presentation }
        try model.commitTaskSurface(project.make(), id:id, ticket:nil)
        model.detachedIDs.insert(id)
        guard windows.show(id,at:NSPoint(x:-16500,y:-16500)), let panel = windows.panel(for:id),
              let host = panel.contentView else { throw PipelineFailure.presentation }
        await windows.waitForInitialLayout(id)
        guard let web = GoalProtocolCheck.web(host) else { throw PipelineFailure.presentation }
        try await GoalProtocolCheck.waitFor {
            try await web.evaluateJavaScript("!!document.querySelector('textarea')") as? Bool == true
        }
        _ = try await web.evaluateJavaScript("const n=document.querySelector('textarea');n.value='hello';n.dispatchEvent(new Event('input')); void 0")
        try hover(panel,true)
        for (name,size) in [("initial",panel.frame.size),("narrow",NSSize(width:300,height:196)),("large",NSSize(width:508,height:420))] {
            if name != "initial" {
                panel.setContentSize(size)
                windows.windowDidEndLiveResize(Notification(name:NSWindow.didEndLiveResizeNotification,object:panel))
            }
            try await Task.sleep(for:.milliseconds(260))
            let fits = try await web.evaluateJavaScript("""
                (() => {
                  const box=s=>document.querySelector(s).getBoundingClientRect();
                  const paper=box('main'), editor=box('textarea'), footer=box('footer');
                  return paper.top===0 && paper.left===0 && paper.right===innerWidth && paper.bottom===innerHeight &&
                    editor.top===0 && editor.width===innerWidth && editor.bottom===footer.top && footer.bottom===innerHeight &&
                    document.querySelector('textarea').value==='hello' && document.documentElement.scrollHeight<=innerHeight+1
                })()
                """) as? Bool
            try await GenerativeLatencyCheck.capture(panel,to:URL(fileURLWithPath:"/tmp/orvlet-adaptive-paper-\(name).png"))
            try StateMachineCheck.require(fits == true && panel.frame.size == size,
                "The \(name) editor fills its window, preserves input and keeps the footer at the bottom", &checks)
        }
    }

    private static func nestedOutput(_ panel: NSPanel, web: WKWebView, checks: inout [String]) async throws {
        let start = panel.frame
        try hover(panel, true)
        _ = try await web.evaluateJavaScript("""
            (() => {
                const main = document.querySelector('main');
                main.style.height = main.offsetHeight + 'px';
                const out = document.createElement('div');
                out.id = 'preview'; out.hidden = true; main.append(out);
                document.querySelector('#toggle').addEventListener('click', e => {
                    e.stopImmediatePropagation();
                    const canvas = document.createElement('canvas');
                    canvas.width = canvas.height = 256;
                    canvas.style.cssText = 'display:block;margin:auto';
                    const g = canvas.getContext('2d');
                    g.fillStyle = '#786ca0'; g.beginPath(); g.arc(128,128,106,0,2*Math.PI); g.fill();
                    out.append(canvas); out.hidden = false;
                }, {capture:true, once:true});
            })()
            """)
        try await Task.sleep(for: .milliseconds(220))
        try await CardAppProbe.click(web, "#toggle")
        try hover(panel, false)
        try await Task.sleep(for: .milliseconds(750))
        let visible = try await web.evaluateJavaScript("""
            document.querySelector('#preview canvas').getBoundingClientRect().bottom <= innerHeight &&
            document.documentElement.scrollHeight <= innerHeight+2 && scrollY === 0
            """) as? Bool
        let expanded = panel.frame
        let hidden = rect(panel,"floating-return") == nil && rect(panel,"card-more") == nil
        try await modifiers(.command, in: panel)
        let stayedHidden = rect(panel,"card-more") == nil
        try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath:"/tmp/orvlet-adaptive-nested-output.png"))
        try await modifiers([], in: panel)
        try StateMachineCheck.require(visible == true && expanded.height > start.height + 230 &&
            expanded.maxY == start.maxY && panel.frame == expanded && hidden && stayedHidden,
            "Nested output fits without moving the top edge \(start) -> \(expanded), visible \(visible == true), toolbar hidden \(hidden), Command kept it hidden \(stayedHidden)", &checks)
        _ = try await web.evaluateJavaScript("document.querySelector('#preview').remove()")
        try await GoalProtocolCheck.waitFor { abs(panel.frame.height - start.height) < 3 }
        _ = try await web.evaluateJavaScript("document.querySelector('main').style.height = ''; void 0")
        try hover(panel, true)
    }

    private static func adaptiveDocument(_ checks: inout [String]) async throws {
        let trial = FreshExperiment(), model = trial.model
        model.isLiveTest = true
        model.settings.reduceMotion = true
        model.settings.appearance = .light
        let windows = model.floatingWindows, id = UUID()
        defer {
            model.commandRuns.removeAll()
            windows.dismiss(id, returning: false)
            model.detachedIDs.remove(id)
            trial.finish()
        }
        let app = CardProgram(html: """
            <main class="calm-stack">
            <div class="line"><span>Available</span><span class="calm-label">December</span></div>
            <div class="calm-value">$840</div>
            <div class="bar"><div></div></div>
            <div class="line"><span class="calm-label">$360 of $1,200 used</span><button id="toggle">Details</button></div>
            <section hidden></section></main>
            """, script: """
            const button=document.querySelector('button'), list=document.querySelector('section');
            for (const [name,cost] of [['Printing',42],['Binding',58],['Paper',35],['Ink',65],['Proofs',60],['Delivery',32],['Storage',28],['Supplies',40]]) {
              const row=document.createElement('div'); row.className='line';
              row.innerHTML='<span>'+name+'</span><b>$'+cost+'</b>'; list.append(row);
            }
            button.onclick=()=>{ list.hidden=!list.hidden; button.textContent=list.hidden?'Details':'Hide' };
            """, css: """
            main.calm-stack{gap:9px}.line{display:flex;align-items:center;justify-content:space-between}
            .bar,.bar div{height:6px;border-radius:5px;background:var(--soft)}.bar div{width:30%;background:var(--accent)}
            section .line{padding:10px 0;border-top:1px solid var(--line);font-size:12px}b{font-weight:500}
            """, checks:[.init(selector:"#toggle",text:"Printing")])
        var surface = TaskSurface(title:"Studio budget",markup:try app.markup(),fields:[],actions:[],state:[:])
        surface.markup.usage = "Open Details to review expenses. Select Hide to return to your balance."
        try model.commitTaskSurface(surface, id:id, ticket:nil)
        let original = model.work.view(id)?.height
        guard let view = model.work.view(id) else { throw PipelineFailure.execution }
        try await checkEditPosition(model,view:view,checks:&checks)
        model.detachedIDs.insert(id)
        func open() async throws -> (NSPanel, WKWebView) {
            guard windows.show(id,at:NSPoint(x:-16000,y:-16000)), let panel = windows.panel(for:id),
                  let host = panel.contentView, !panel.isKeyWindow else { throw PipelineFailure.execution }
            try await GoalProtocolCheck.waitFor {
                guard let web = GoalProtocolCheck.web(host) else { return false }
                return try await web.evaluateJavaScript("!!document.querySelector('#toggle')") as? Bool == true
            }
            guard let web = GoalProtocolCheck.web(host) else { throw PipelineFailure.execution }
            return (panel,web)
        }
        func capture(_ panel:NSPanel, _ name:String) async throws {
            try await Task.sleep(for:.milliseconds(220))
            try await GenerativeLatencyCheck.capture(panel,to:URL(fileURLWithPath:"/tmp/orvlet-adaptive-\(name).png"))
        }
        let (panel,web) = try await open()
        await windows.waitForInitialLayout(id)
        let firstSize = panel.frame
        func checkUsage(_ owner:NSPanel, _ name:String) async throws {
            let before = owner.frame
            let prefix = name == "window" ? "floating-" : "attached-"
            try hover(owner, true)
            try await capture(owner, name + "-rest")
            guard let host = owner.contentView, let original = GoalProtocolCheck.web(host),
                  let chat = rect(owner,"card-open-chat"), let more = rect(owner,"card-more"),
                  let fold = rect(owner,prefix + "return"), chat.midX < more.midX, before.contains(chat),
                  before.contains(more), before.contains(fold), rect(owner,"card-usage-text") == nil
            else { throw AppError.message("Missing stationary controls in " + name) }
            let document = original.convert(original.bounds, to: host)
            let status = rect(owner,"card-edit-status")
            func stationary() -> Bool {
                owner.frame == before && rect(owner,"card-open-chat") == chat && rect(owner,"card-more") == more &&
                rect(owner,"card-edit-status") == status && original.convert(original.bounds, to: host) == document
            }
            func hidden() -> Bool {
                rect(owner,prefix + "favorite") == nil && rect(owner,prefix + "pin") == nil
            }
            try StateMachineCheck.require(hidden() && rect(owner,prefix + "delete") == nil,
                name + " initially exposes only chat and more at the right", &checks)
            try await modifiers(.command, in: owner, wait: 70)
            try StateMachineCheck.require(stationary(), name + " keeps its content in place during reveal", &checks)
            if !model.motionReduced {
                try await GenerativeLatencyCheck.capture(owner, to: URL(fileURLWithPath: "/tmp/orvlet-adaptive-\(name)-entering.png"))
            }
            try await capture(owner, name + "-command")
            guard let star = rect(owner,prefix + "favorite"), let pin = rect(owner,prefix + "pin")
            else { throw AppError.message("Missing Command buttons in " + name) }
            try StateMachineCheck.require(before.contains(star) && before.contains(pin) &&
                star.maxX <= pin.minX && pin.maxX <= chat.minX,
                "\(name) fits the shortcuts before chat \(star) \(pin) \(chat) in \(before)", &checks)
            try StateMachineCheck.require(rect(owner,prefix + "close") == fold && stationary(),
                name + " keeps the title bar and tool in place after reveal", &checks)
            func starPixels() throws -> Data {
                guard let host = owner.contentView else { throw PipelineFailure.presentation }
                let area = host.convert(owner.convertFromScreen(star), from:nil).insetBy(dx: 5, dy: 5)
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: area) else { throw PipelineFailure.presentation }
                host.cacheDisplay(in: area, to: bitmap)
                guard let pixels = bitmap.representation(using:.png, properties:[:]) else { throw PipelineFailure.presentation }
                return pixels
            }
            let empty = try starPixels()
            try await clickCorner(owner, prefix + "favorite", flags: .command)
            try await GoalProtocolCheck.waitFor { model.isFavoriteCard(id) }
            let commands = CardCommands(model:model, id:id, includeOriginal:false, showsDeletion:false)
            let unfavorite = model.favoriteActionLabel(removing:true)
            let font = NSFont.menuFont(ofSize:0)
            let widths = [unfavorite, model.favoriteProtectionLabel].map {
                ($0 as NSString).size(withAttributes:[.font:font]).width
            }
            try StateMachineCheck.require(commands.actions.contains { $0.id == unfavorite } &&
                widths.allSatisfy { $0 < 175 } && !commands.canDelete,
                name + " has short Favorites menu labels and an explicit way to remove protection", &checks)
            try await capture(owner, name + "-protected")
            try StateMachineCheck.require(try starPixels() != empty,
                name + " immediately redraws the star itself after the pointer click", &checks)
            model.scheduleCardTrash(id, owner:id)
            try StateMachineCheck.require(model.pendingCardTrash[id] == nil && owner.frame == before &&
                rect(owner,prefix + "favorite") == star && rect(owner,prefix + "close") == fold,
                name + " protects this card and keeps both corners fixed", &checks)
            try await modifiers([.command,.shift], in: owner)
            let closing = try dragLockedTitle(owner, release: [])
            try StateMachineCheck.require(closing && stationary() && rect(owner,prefix + "close") == fold
                && rect(owner,prefix + "trash") == nil && model.pendingCardTrash.isEmpty && model.work.view(id)?.closed != true,
                name + " offers close when locked and cancels without moving if modifiers are released", &checks)
            try await modifiers(.command, in: owner)
            try await press(owner, prefix + "favorite")
            try await GoalProtocolCheck.waitFor { !model.isFavoriteCard(id) }
            func pinned() -> Bool { name == "window" ? owner.level == .floating : model.pinned }
            let wasPinned = pinned()
            try await clickCorner(owner, prefix + "pin", flags: .command)
            try StateMachineCheck.require(pinned() != wasPinned, name + " toggles pin on the hovered card", &checks)
            try await press(owner, prefix + "pin")
            try await modifiers([], in: owner)
            if !model.motionReduced {
                try await modifiers(.command, in: owner, wait: 60)
                try await modifiers([], in: owner)
                try StateMachineCheck.require(hidden() && stationary(),
                    name + " leaves no button behind after a quick Command tap", &checks)
            }
            try StateMachineCheck.require(pinned() == wasPinned && hidden() && stationary() && rect(owner,prefix + "return") == fold,
                name + " retracts both shortcuts without moving the card, chat, menu or document", &checks)
            // Exercise the shared menu command without tracking a popup on the user's screen.
            func chooseHelp(_ label: String) throws {
                let point = NSPoint(x: 80, y: host.isFlipped ? 16 : host.bounds.height - 16)
                guard let title = host.hitTest(host.convert(point, to: host.superview)) as? WindowDragArea.DragView,
                      let actions = title.cardCommands?.forMoreMenu.actions,
                      let help = actions.first(where: { $0.id == label })
                else { throw AppError.message("Missing " + label + " in " + name) }
                try StateMachineCheck.require(!actions.contains { $0.id == model.userText("打开对话", "Open chat") },
                    name + " keeps help in More without repeating the chat button", &checks)
                help.perform()
            }
            try chooseHelp(model.userText("使用方法", "How to use"))
            try await GoalProtocolCheck.waitFor { rect(owner,"card-usage-text") != nil }
            try await SideScreenCheck.snapshot(owner,path:"/tmp/orvlet-usage-\(name).png")
            try StateMachineCheck.require(rect(owner,"card-usage-text").map { owner.frame.contains($0) } == true &&
                owner.frame == before && rect(owner,"card-open-chat") == chat,
                "\(name) opens the help layer without resizing or shifting its controls", &checks)
            try chooseHelp(model.userText("收起使用方法", "Hide instructions"))
            try await GoalProtocolCheck.waitFor { rect(owner,"card-usage-text") == nil }
            try StateMachineCheck.require(GoalProtocolCheck.web(host) === original && owner.frame == before && !owner.isKeyWindow,
                "\(name) restores the mounted tool after help without taking focus", &checks)
            try await clickCorner(owner, "card-open-chat", flags: [])
            try StateMachineCheck.require(model.conversationTaskID == id && model.conversationHistoryVisible,
                name + " opens the displayed card's chat in one click", &checks)
            model.selectChat(false)
            try hover(owner, false)
        }
        let transition = "getComputedStyle(document.querySelector('#toggle')).transitionDuration"
        let reduced = try await web.evaluateJavaScript(transition) as? String
        try StateMachineCheck.require(reduced == "0s", "Reduced motion disables WebKit button transitions", &checks)
        model.settings.reduceMotion = false
        if !model.motionReduced {
            try await GoalProtocolCheck.waitFor {
                try await web.evaluateJavaScript(transition + ".includes('0.14s')") as? Bool == true
            }
            let feedback = try await web.evaluateJavaScript("""
                (() => {
                    const css=getComputedStyle(document.querySelector('#toggle'));
                    return css.transitionProperty === 'background-color, border-color, opacity' && css.transform === 'none'
                })()
                """) as? Bool
            try StateMachineCheck.require(feedback == true && firstSize == panel.frame,
                "Turning motion on updates the mounted button without moving or replacing its window", &checks)
        }
        try await checkUsage(panel,"window")
        model.settings.reduceMotion = true
        try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript(transition) as? String == "0s" }
        try await nestedOutput(panel, web:web, checks:&checks)
        let run = RequestRun(model:model)
        run.context = TaskRequestContext(input:"Change the display",receivedAt:.now,startPolicy:.interfaceFirst,
                                         submittedTaskID:id,owner:.workspace(id))
        model.commandRuns = [run]
        try StateMachineCheck.require(model.cardEditStatus(id) == nil, "An ordinary conversation is not a design edit", &checks)
        run.editingCards.insert(id)
        model.transitionRequest(to:.executing)
        try await Task.sleep(for:.milliseconds(100))
        try StateMachineCheck.require(rect(panel,"card-edit-status") == nil && !panel.ignoresMouseEvents,
            "A quick edit does not flash a progress indicator or block input", &checks)
        try await Task.sleep(for:.milliseconds(400))
        try await capture(panel,"editing")
        let small = panel.frame
        try StateMachineCheck.require(firstSize == small && !panel.ignoresMouseEvents,
            "The first measured frame of a generated document remains fixed through its reveal", &checks)
        try StateMachineCheck.require(small.width <= 370 && small.height <= 212 && model.cardEditStatus(id) == .editing
            && model.cardEditStatus(UUID()) == nil && rect(panel,"card-edit-status").map { panel.frame.contains($0) } == true,
            "Sparse content fits a compact window and shows progress only on the edited card (\(small.size))", &checks)
        model.transitionRequest(to:.verifying)
        try StateMachineCheck.require(model.cardEditStatus(id) == .checking, "Checking is distinct from a confirmed edit", &checks)
        _ = try await web.evaluateJavaScript("document.querySelector('#toggle').click()")
        try await GoalProtocolCheck.waitFor { panel.frame.height > small.height + 210 }
        model.commandRuns.removeAll()
        model.settings.reduceMotion = false
        func edgeSamples() throws -> [NSColor] {
            guard let host = panel.contentView else { throw PipelineFailure.presentation }
            let edge = NSRect(x: host.bounds.midX, y: host.isFlipped ? host.bounds.maxY - 6 : 0, width: 2, height: 6)
            guard let image = host.bitmapImageRepForCachingDisplay(in: edge) else { throw PipelineFailure.presentation }
            host.cacheDisplay(in: edge, to: image)
            return try (0..<image.pixelsHigh).map { y in
                guard let color = image.colorAt(x: image.pixelsWide / 2, y: y)?.usingColorSpace(.sRGB)
                else { throw PipelineFailure.presentation }
                return color
            }
        }
        try await Task.sleep(for: .milliseconds(150))
        let frameBeforeUpdate = panel.frame
        let resting = try edgeSamples()
        func edgeDifference() throws -> CGFloat {
            let current = try edgeSamples()
            return zip(current, resting).map { a, b in
                abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent)
                    + abs(a.blueComponent - b.blueComponent)
            }.max() ?? 0
        }
        // Without display ticks the first intermediate frame comes one third
        // into the 1.1 s animation. Sample through the midpoint on both paths.
        let started = ContinuousClock.now
        model.recordTaskOutcome(id,.succeeded,edit:true)
        try await capture(panel,"updated")
        var peak = try edgeDifference()
        while ContinuousClock.now < started + .milliseconds(550) {
            try await Task.sleep(for: .milliseconds(45))
            peak = max(peak, try edgeDifference())
        }
        try await Task.sleep(until: started + .milliseconds(1250), clock: .continuous)
        let settled = try edgeDifference()
        try StateMachineCheck.require(panel.frame == frameBeforeUpdate && !panel.ignoresMouseEvents &&
            (model.motionReduced ? peak < 0.04 : peak > 0.1) && settled < 0.04,
            "An edit briefly lights the card edge without moving it or blocking input (\(peak), \(settled))", &checks)
        try await capture(panel,"updated-settled")
        model.settings.reduceMotion = true
        let fits = try await web.evaluateJavaScript("""
            (()=>{const last=document.querySelector('section').lastChild.getBoundingClientRect();
              return last.bottom<=innerHeight && document.documentElement.scrollWidth<=innerWidth})()
            """) as? Bool
        try StateMachineCheck.require(fits == true && small.maxY == panel.frame.maxY && model.cardEditStatus(id) == .updated,
            "Revealing the details exposes the last row without dragging and keeps the top edge fixed", &checks)
        model.settings.appearance = .dark
        model.recordTaskOutcome(id,.failed,edit:true)
        _ = try await web.evaluateJavaScript("document.querySelector('#toggle').click()")
        try await GoalProtocolCheck.waitFor { abs(panel.frame.height - small.height) < 3 }
        try await capture(panel,"failed")
        try StateMachineCheck.require(model.cardEditStatus(id) == .failed && rect(panel,"card-edit-status") != nil,
            "An unsuccessful edit replaces the previous success while keeping the original controls", &checks)
        model.taskActivityReceipts[id] = .init(activity:.succeeded,created:Date(timeIntervalSinceNow:-12),edit:true)
        try StateMachineCheck.require(model.cardEditStatus(id) == nil, "Completed edits leave no permanent status text", &checks)
        let manual = NSSize(width:410,height:266)
        panel.setContentSize(manual)
        windows.windowDidEndLiveResize(Notification(name:NSWindow.didEndLiveResizeNotification,object:panel))
        _ = try await web.evaluateJavaScript("document.querySelector('#toggle').click()")
        try await Task.sleep(for:.milliseconds(300))
        try StateMachineCheck.require(panel.frame.size == manual, "An explicit resize takes priority over content changes", &checks)
        windows.dismiss(id, returning:true)
        let (again,doc) = try await open()
        try await Task.sleep(for:.milliseconds(300))
        try StateMachineCheck.require(again.frame.size == manual, "Folding and reopening preserves the chosen size", &checks)
        windows.restoreDefaultSize(id)
        try await GoalProtocolCheck.waitFor { abs(again.frame.height-small.height)<3 && again.frame.width == small.width }
        _ = try await doc.evaluateJavaScript("document.querySelector('section').style.height='1400px';document.querySelector('#toggle').click()")
        try await GoalProtocolCheck.waitFor { again.frame.height > 500 }
        let scrollable = try await doc.evaluateJavaScript("document.documentElement.scrollHeight > innerHeight") as? Bool
        try StateMachineCheck.require(again.frame.height <= 720 && scrollable == true && model.work.view(id)?.height == original,
            "Restoring automatic sizing bounds long content, retains scrolling and leaves the saved project unchanged", &checks)
        // Return the list to its natural height before checking an output that fits.
        _ = try await doc.evaluateJavaScript("""
            document.querySelector('#toggle').click();
            document.querySelector('section').style.removeProperty('height');
            document.querySelector('main').style.minWidth='420px'; void 0
            """)
        // The value uses viewport-relative type. Check after WebKit has laid
        // out at the wider width, including the resulting line-height change.
        try await GoalProtocolCheck.waitFor {
            guard again.frame.width >= 420 && again.frame.height <= 215 else { return false }
            return try await doc.evaluateJavaScript("""
                Math.abs(document.querySelector('main').getBoundingClientRect().bottom - innerHeight) <= 2
                """) as? Bool == true
        }
        let wide = again.frame
        try await Task.sleep(for:.milliseconds(400))
        let fitsWidth = try await doc.evaluateJavaScript("""
            document.documentElement.scrollWidth <= innerWidth+2 &&
                document.querySelector('main').getBoundingClientRect().left === 0 &&
                document.querySelector('main').getBoundingClientRect().right === innerWidth &&
                document.querySelector('.line').getBoundingClientRect().right <= innerWidth - 12
            """) as? Bool
        try StateMachineCheck.require(fitsWidth == true && again.frame == wide && wide.width <= 520,
            "An intrinsic minimum width fits with both margins and settles at \(wide.size), observed \(again.frame.size)", &checks)
        try await capture(again,"wide")
        try await checkCardShortcuts(again, web: doc, model: model, id: id, checks: &checks)
        // Use the bottom of the offscreen display. Expanding here used to
        // push the whole window (and the control to collapse it) upwards.
        again.setFrameOrigin(NSPoint(x: again.frame.minX, y: -22000 + 8))
        let atEdge = again.frame
        try hover(again,true)
        try await CardAppProbe.click(doc, "#toggle")
        try await Task.sleep(for: .milliseconds(450))
        try await capture(again, "bottom-edge")
        let reachable = try await doc.evaluateJavaScript("""
            (() => {
                const rows = document.querySelector('section');
                rows.lastElementChild.scrollIntoView({block:'end',behavior:'instant'});
                return !rows.hidden && scrollY > 0 && rows.lastElementChild.getBoundingClientRect().bottom <= innerHeight + 1;
            })()
            """) as? Bool
        try StateMachineCheck.require(again.frame == atEdge && reachable == true,
            "At the screen edge the button stays put and the last row scrolls into view \(atEdge) -> \(again.frame)", &checks)
        try hover(again,false)
        try await Task.sleep(for:.milliseconds(740))
        try await capture(again,"bottom-fit")
        let fitsAbove = try await doc.evaluateJavaScript("""
            document.documentElement.scrollHeight <= innerHeight + 2 && scrollY === 0 &&
            document.querySelector('#toggle').getBoundingClientRect().top >= 0 &&
            document.querySelector('section').lastElementChild.getBoundingClientRect().bottom <= innerHeight + 1
            """) as? Bool
        try StateMachineCheck.require(again.frame.minY == atEdge.minY && again.frame.height > atEdge.height &&
            fitsAbove == true, "Once the pointer leaves, the bottom card can fit the entire list above the screen edge", &checks)
        windows.dismiss(id,returning:false)
        model.detachedIDs.remove(id)
        model.selectedTaskID = id
        model.collapsed = false
        model.pinned = true
        model.pointerInside = false
        model.settings.appearance = .light
        model.recordTaskOutcome(id,.succeeded,edit:true)
        let side = NSPanel(contentRect:NSRect(x:-16000,y:-16000,width:328,height:220),
                           styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let cardFrame = side.frame
        func layoutSide() {
            let frame = model.collapsed ? NSRect(origin: cardFrame.origin, size: model.fullCompactSize) : cardFrame
            model.shellLayout = ShellLayout(frame: frame, compact: model.collapsed ? frame : .zero,
                                            content: model.collapsed ? .zero : frame, edge: nil)
            side.setFrame(frame, display: true)
        }
        layoutSide()
        let host = NSHostingView(rootView: ContentView(model: model))
        host.sizingOptions = []
        side.contentView = host
        side.orderBack(nil)
        defer { model.onResize = nil; side.orderOut(nil); side.contentView = nil }
        try await capture(side,"pinned")
        model.pointerChanged(true)
        try await checkUsage(side,"side")
        model.pointerChanged(false)
        try StateMachineCheck.require(model.detailControlsVisible && rect(side,"card-edit-status").map { side.frame.contains($0) } == true,
            "A pinned side card keeps its edit visible during the exit delay", &checks)
        try await Task.sleep(for:.milliseconds(650))
        try await GenerativeLatencyCheck.capture(side, to:URL(fileURLWithPath:"/tmp/orvlet-adaptive-side-idle.png"))
        try StateMachineCheck.require(rect(side,"card-more") == nil && side.frame == cardFrame,
            "The attached title bar also hides without changing window size", &checks)
        model.recordTaskOutcome(id,.succeeded)
        try StateMachineCheck.require(model.cardEditStatus(id) == nil && !model.detailControlsVisible,
            "Ordinary results do not reveal edit controls on a tucked side card", &checks)
        model.pointerInside = true
        try hover(side, true)
        model.onResize = { _ in layoutSide() }
        try StateMachineCheck.require(model.handleCardDelete(in:side, shell:side) && model.pendingCardTrash[id]?.owner == id,
            "Delete on the selected attached card starts the undoable countdown", &checks)
        guard var early = model.pendingCardTrash[id] else { throw PipelineFailure.execution }
        early.phase = .arriving
        model.undoCardTrash(id, countdown: early)
        try StateMachineCheck.require(model.pendingCardTrash[id] == nil && !model.collapsed,
            "Undo from the first frame of keyboard deletion still restores the attached card after the clock starts", &checks)
        try await GoalProtocolCheck.waitFor { rect(side,"attached-return") != nil }
        try StateMachineCheck.require(model.handleCardDelete(in:side, shell:side),
            "Another Delete is accepted on the restored card", &checks)
        try await press(side, "capsule-trash-undo-" + id.uuidString)
        try StateMachineCheck.require(model.pendingCardTrash[id] == nil && !model.collapsed,
            "Immediate Undo on the rendered keyboard deletion restores the attached card", &checks)
        try hover(side, true)
        try await modifiers([.command, .shift], in: side)
        try await capture(side, "attached-trash")
        try await press(side, "attached-trash")
        let undoID = "capsule-trash-undo-" + id.uuidString
        model.undoCardTrash(id, countdown: early)
        try StateMachineCheck.require(model.pendingCardTrash[id] != nil,
            "Undo for the previous request cannot cancel a later deletion of the same card", &checks)
        try StateMachineCheck.require(model.collapsed && side.frame.size == model.fullCompactSize
            && rect(side, undoID) != nil && model.work.snapshot.trash?[id] == nil,
            "An attached card immediately folds to a countdown in the strip before deletion", &checks)
        try await modifiers([], in: side)
        try await capture(side, "attached-undo")
        try await press(side, undoID)
        try StateMachineCheck.require(model.pendingCardTrash.isEmpty && !model.collapsed && model.pinned
            && side.frame == cardFrame && rect(side, "attached-return") != nil,
            "Undo restores the same expanded and pinned side card", &checks)
        try hover(side, true)
        try await modifiers(.command, in: side)
        try await capture(side, "attached-close")
        let selected = model.work.view(id)?.selected
        try await clickCorner(side, "attached-close", flags: .command)
        try await modifiers([], in: side)
        try StateMachineCheck.require(model.work.view(id)?.closed == true && model.work.view(id)?.selected == selected
            && model.work.snapshot.trash?[id] == nil && model.pendingCardTrash.isEmpty,
            "Clicking the attached Command cross closes the card and keeps the same saved project", &checks)
        _ = model.openLibraryCard(id, at: NSPoint(x: -16000, y: -16000))
        await windows.waitForInitialLayout(id)
        guard let locked = windows.panel(for: id) else { throw AppError.message("Missing reopened card") }
        model.favoriteLibraryCards([id],true)
        try hover(locked,true)
        try await modifiers([.command,.shift], in: locked)
        let closing = try dragLockedTitle(locked, release: [.command,.shift])
        try await modifiers([], in: side)
        try StateMachineCheck.require(closing && model.work.view(id)?.closed == true && model.isFavoriteCard(id)
            && model.work.view(id)?.selected == selected && model.pendingCardTrash.isEmpty && !locked.isVisible,
            "Dragging a locked window out by its title closes it without deleting the project", &checks)
        model.favoriteLibraryCards([id],false)
        _ = model.openLibraryCard(id, at: NSPoint(x: -16000, y: -16000))
        await windows.waitForInitialLayout(id)
        guard let last = windows.panel(for: id) else { throw AppError.message("Missing unlocked card") }
        last.makeFirstResponder(nil)
        try StateMachineCheck.require(CardDeleteKey.matches(deleteEvent(in:last), in:last) &&
            CardDeleteKey.matches(deleteEvent(in:last, code:117), in:last) &&
            !CardDeleteKey.matches(deleteEvent(in:last, held:true), in:last) &&
            !CardDeleteKey.matches(deleteEvent(in:side), in:last) &&
            model.handleCardDelete(in:last, shell:side),
            "Delete and forward Delete target the selected window while repeats and other windows are ignored", &checks)
        try await Task.sleep(for: .milliseconds(120))
        try StateMachineCheck.require(!last.isVisible && side.frame.size == model.fullCompactSize && rect(side, undoID) != nil,
            "With Reduce Motion, keyboard deletion goes straight into the main strip", &checks)
        try await Task.sleep(for: .milliseconds(3300))
        try StateMachineCheck.require(rect(side, undoID) == nil && windows.panel(for: id) == nil
            && model.work.snapshot.trash?[id]?.view?.selected == selected && model.pendingCardTrash.isEmpty,
            "After expiry only the task row disappears and the project is recoverable in Trash", &checks)
    }

    static func run() async throws -> [String] {
        let suite = "orvlet-floating-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.settings.capsuleMode = .floating
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.autoAdapt = false
        model.settings.reduceMotion = true
        model.settings.appearance = .light
        var checks: [String] = []
        try await filledEditor(&checks)
        try await titleSequence(&checks)
        try await adaptiveDocument(&checks)
        var tea = SideTask(kind: .timer, title: "Green tea")
        tea.duration = 300
        tea.pausedSeconds = 300
        var coffee = SideTask(kind: .timer, title: "Coffee")
        coffee.duration = 300
        coffee.pausedSeconds = 300
        let page = SideTask(id: model.browser.id, kind: .web, title: "Reading source")
        model.sideTasks = [tea, coffee, page]
        let anchor = NSRect(x: -16000, y: -16000, width: 136, height: 116)
        model.shellLayout = ShellLayout.place(anchor: anchor, content: nil, orientation: .vertical,
            screen: NSRect(x: -18000, y: -18000, width: 5000, height: 5000), edge: .left)
        let shell = ShellPanel(contentRect: anchor, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let windows = model.floatingWindows
        let focus = BackgroundFocusCheck()
        defer {
            for id in [tea.id, coffee.id, page.id] { windows.dismiss(id, returning: false) }
            shell.orderOut(nil)
            shell.contentView = nil
            model.taskClock?.invalidate()
            model.browser.dispose()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
        }
        func open(_ id: UUID) throws -> NSPanel {
            model.detachedIDs.insert(id)
            windows.show(id, at: NSPoint(x: -16000, y: -16000))
            guard let panel = windows.panel(for: id), !panel.isKeyWindow,
                  NSScreen.screens.allSatisfy({ !$0.frame.intersects(panel.frame) }) else {
                throw AppError.message("Independent windows must remain isolated from the desktop")
            }
            return panel
        }
        try await checkTimerDrag(model, shell: shell, entries: [tea.id, coffee.id], checks: &checks)
        let first = try open(tea.id)
        let second = try open(coffee.id)
        windows.show(tea.id, at: nil)
        try StateMachineCheck.require(first !== second && windows.panel(for: tea.id) === first &&
            first.title == tea.title && second.title == coffee.title && first.level == .floating,
            "Two equal timers have distinct panel identities and a repeated open reuses the same panel", &checks)
        model.selectedTaskID = page.id
        func web(in view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            for child in view.subviews { if let item = web(in: child) { return item } }
            return nil
        }
        try await Task.sleep(for: .milliseconds(220))
        let teaToggle = "timer-toggle-" + tea.id.uuidString
        let coffeeToggle = "timer-toggle-" + coffee.id.uuidString
        guard let content = first.contentView, let toggle = rect(first, teaToggle),
              let remaining = rect(first, "timer-remaining-" + tea.id.uuidString) else {
            throw AppError.message("Missing floating countdown or toggle")
        }
        try StateMachineCheck.require(first.frame.contains(toggle) && first.frame.contains(remaining) &&
            rect(first, coffeeToggle) == nil && rect(second, teaToggle) == nil && rect(second, coffeeToggle) != nil,
            "Each separate timer window shows only its own countdown", &checks)
        try hover(first, true)
        try await modifiers(.command, in: second)
        try StateMachineCheck.require(rect(first, "floating-pin") != nil && rect(first, "floating-close") != nil &&
            rect(second, "floating-pin") == nil && rect(second, "floating-return") == nil &&
            rect(first, teaToggle) == toggle && rect(first, "timer-remaining-" + tea.id.uuidString) == remaining,
            "Only the hovered timer reveals actions, even when Command arrives in a different panel", &checks)
        try hover(first, false, flags: .command)
        try hover(second, true, flags: .command)
        try await Task.sleep(for:.milliseconds(240))
        try StateMachineCheck.require(rect(first, "floating-pin") == nil && rect(second,"card-more") == nil,
            "Passing over a hidden title with Command held cannot reveal it before a close", &checks)
        try await modifiers([], in: second)
        try StateMachineCheck.require(rect(second, "floating-pin") == nil && rect(second, "floating-return") != nil,
            "Releasing Command restores ordinary hover", &checks)
        try hover(second, false)
        try hover(first, true)
        try await press(first, teaToggle)
        try StateMachineCheck.require(model.sideTasks.first(where: { $0.id == tea.id })?.deadline != nil &&
            model.sideTasks.first(where: { $0.id == coffee.id })?.deadline == nil,
            "A detached timer control operates only its own countdown while a different task is selected", &checks)
        try await GenerativeLatencyCheck.capture(first, to: URL(fileURLWithPath: "/tmp/orvlet-floating-timer.png"))
        let point = NSPoint(x: 80, y: content.isFlipped ? 17 : content.bounds.height - 17)
        guard let title = content.hitTest(content.convert(point, to: content.superview)) as? WindowDragArea.DragView,
              let click = NSEvent.mouseEvent(with: .rightMouseDown, location: content.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: first.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1),
              let menu = title.menu(for: click), menu.items.first?.title == model.settings.commandBarLanguage.text("打开对话", "Open chat")
        else { throw AppError.message("Missing conversation on the floating timer title") }
        menu.performActionForItem(at: 0)
        let snapshot = CommandSnapshot(model, owner: model.conversationTaskID, forced: false)
        guard model.conversationTaskID == tea.id, let handle = snapshot.targets.first(where: { $0.value.id == tea.id })?.key
        else { throw AppError.message("The title did not bind the chosen timer") }
        model.commandUnderstandingCheck = { _ in
            JSONText.encode(["action":"control","target":handle,"operation":"pause"])
        }
        model.command = "暂停"
        model.sendCommand()
        await model.dialogueJob?.value
        model.commandUnderstandingCheck = nil
        try StateMachineCheck.require(model.conversationHistoryVisible && model.conversationTaskID == tea.id && model.messages.last(where: { $0.isUser })?.taskID == tea.id
            && model.sideTasks.first(where: { $0.id == tea.id })?.deadline == nil && model.selectedTaskID == page.id,
            "A floating title instruction pauses only that timer without changing the selected page", &checks)
        model.selectChat(false)
        model.timerAction(tea.id, action: "toggle")
        try await checkReflow(model: model, timerPanel: first, timerID: tea.id, open: open, web: web, checks: &checks)
        windows.setPinned(false, for: tea.id)
        let resized = NSSize(width: 400, height: 278)
        first.setContentSize(resized)
        first.performClose(nil)
        try StateMachineCheck.require(windows.panel(for: tea.id) == nil && !model.detachedIDs.contains(tea.id) &&
            model.sideTasks.first(where: { $0.id == tea.id })?.deadline != nil && second.isVisible,
            "Close returns one running timer to the strip without interrupting the other panel", &checks)
        let reopened = try open(tea.id)
        try hover(second, true)
        try await GoalProtocolCheck.waitFor { rect(second,"floating-return") != nil }
        try StateMachineCheck.require(reopened.level == .normal && reopened.frame.size == resized,
            "Explicit size and pin choices survive a round trip", &checks)
        guard let other = second.contentView,
              let otherTitle = other.hitTest(other.convert(NSPoint(x: 80, y: other.isFlipped ? 17 : other.bounds.height - 17), to: other.superview)) as? WindowDragArea.DragView,
              let otherMenu = otherTitle.menu(for: click), otherMenu.items.last?.title == model.deleteTaskLabel,
              otherMenu.items.dropLast().last?.isSeparatorItem == true,
              DebugHarness.accessibleElement("floating-trash", in: other) == nil
        else { throw AppError.message("The unmodified title must keep Delete in the menu") }
        otherMenu.performActionForItem(at: otherMenu.numberOfItems - 1)
        try StateMachineCheck.require(!second.isVisible && model.ambientTasks.contains(where: { $0.id == coffee.id }) && reopened.isVisible
            && model.pendingCardTrash[coffee.id]?.owner == coffee.id && model.pendingCardTrash[tea.id] == nil,
            "Deleting one timer gives only that timer a row in the main strip", &checks)
        try await Task.sleep(for: .milliseconds(3000))
        for _ in 0..<50 {
            if !model.sideTasks.contains(where: { $0.id == coffee.id }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try StateMachineCheck.require(!model.ambientTasks.contains(where: { $0.id == coffee.id }) && windows.panel(for: coffee.id) == nil && windows.panel(for: tea.id) === reopened &&
            !model.sideTasks.contains(where: { $0.id == coffee.id }) &&
            model.sideTasks.contains(where: { $0.id == tea.id }),
            "Deleting one detached timer leaves the other running", &checks)
        shell.contentView = NSHostingView(rootView: ContentView(model: model))
        shell.orderBack(nil)
        let pageView = model.browser.webView
        try await Task.sleep(for: .milliseconds(150))
        let source = try open(page.id)
        try await Task.sleep(for: .milliseconds(180))
        windows.noteInteraction(page.id)
        try StateMachineCheck.require(pageView.window === source && model.browser.webView === pageView && windows.activeSourceID == page.id,
            "The original page viewport transfers to the detached window", &checks)
        let prior = BrowserController(model: model)
        defer { prior.webView.removeFromSuperview(); prior.dispose() }
        shell.contentView?.addSubview(prior.webView)
        prior.setUserPlaybackPaused(false)
        await prior.applyPlaybackPolicy()
        prior.webView.loadHTMLString("""
            <audio muted loop></audio>
            <script>
            const sample = new Uint8Array(8044);
            sample.set([82,73,70,70,100,31,0,0,87,65,86,69,102,109,116,32,16,0,0,0,
                        1,0,1,0,64,31,0,0,64,31,0,0,1,0,8,0,100,97,116,97,64,31,0,0]);
            sample.fill(128,44);
            const track = document.querySelector('audio');
            track.src = URL.createObjectURL(new Blob([sample], {type:'audio/wav'}));
            track.play();
            </script>
            """, baseURL: nil)
        var priorPlaying = false
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(25))
            if (try? await prior.webView.evaluateJavaScript("document.querySelector('audio')?.paused === false")) as? Bool == true {
                priorPlaying = true
                break
            }
        }
        try StateMachineCheck.require(priorPlaying, "The previous source is playing a silent loop", &checks)
        model.browser.sourcePlaybackGesture()
        for _ in 0..<40 where model.playbackCoordinator.owner != page.id {
            try await Task.sleep(for: .milliseconds(25))
        }
        let priorPaused = try await prior.webView.evaluateJavaScript("document.querySelector('audio').paused")
        try StateMachineCheck.require(priorPaused as? Bool == true && !model.browser.playbackSuspended,
            "Playing from a detached page pauses the previous source before allowing playback", &checks)
        try StateMachineCheck.require(windows.activeSourceID == page.id,
            "Starting playback keeps the default detached webpage visible", &checks)
        model.setContentPreference(page.id, source: true)
        model.webURL = "https://example.invalid/playing"
        model.backgroundListening = true
        model.upsertWebTask()
        try StateMachineCheck.require(windows.activeSourceID == page.id,
            "Refreshing background music keeps the explicitly opened page visible", &checks)
        model.setContentPreference(page.id, source: false)
        try await Task.sleep(for: .milliseconds(60))
        try StateMachineCheck.require(windows.activeSourceID == nil, "Hidden page is not used for a reading request", &checks)
        model.browser.setUserPlaybackPaused(true)
        await model.browser.applyPlaybackPolicy()
        model.browser.sourcePlaybackGesture()
        try StateMachineCheck.require(model.browser.userPausedPlayback,
            "A detached card's hidden page cannot resume playback", &checks)
        model.setContentPreference(page.id, source: true)
        try await Task.sleep(for: .milliseconds(60))
        let parked = model.browser
        defer { parked.dispose() }
        model.hasMedia = true
        try model.prepareBrowserForNewTask()
        model.browser.setUserPlaybackPaused(true)
        model.browser.sourcePlaybackGesture()
        parked.sourcePlaybackGesture()
        for _ in 0..<40 where parked.playbackSuspended {
            try await Task.sleep(for: .milliseconds(25))
        }
        try StateMachineCheck.require(model.browser !== parked && model.browser.userPausedPlayback &&
            !parked.playbackSuspended && pageView.window === source,
            "A parked detached source can resume without unlocking the hidden active browser", &checks)
        try model.activateTaskSource(page.id)
        source.performClose(nil)
        try await Task.sleep(for: .milliseconds(180))
        try StateMachineCheck.require(pageView.window === shell && model.browser.webView === pageView &&
            model.sideTasks.first(where: { $0.id == page.id })?.opensSourceByDefault == true &&
            !focus.tookFocus,
            "Switching between card and page preserves the same browser on return without taking focus", &checks)
        return checks
    }

    private static func checkReflow(model: AppModel, timerPanel first: NSPanel, timerID: UUID,
                                    open: (UUID) throws -> NSPanel, web: (NSView) -> WKWebView?,
                                    checks: inout [String]) async throws {
        let windows = model.floatingWindows
        let appearance = model.settings.appearance
        defer { model.settings.appearance = appearance }
        func resize(_ panel: NSPanel, _ width: CGFloat, _ height: CGFloat, _ name: String) async throws {
            panel.setContentSize(NSSize(width: width, height: height))
            panel.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-reflow-\(name).png"))
        }
        func dragTarget(_ panel: NSPanel, _ x: CGFloat, _ top: CGFloat) throws -> WindowDragArea.DragView {
            let point = NSPoint(x: x, y: panel.frame.height - top)
            guard let host = panel.contentView, let parent = host.superview,
                  let target = host.hitTest(parent.convert(point, from: nil)) as? WindowDragArea.DragView else {
                throw AppError.message("Missing draggable window background")
            }
            return target
        }
        func event(_ type: NSEvent.EventType, in panel: NSPanel, at point: NSPoint, clicks: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: clicks, pressure: 1)!
        }
        func doubleClick(_ panel: NSPanel, _ x: CGFloat, _ top: CGFloat) async throws {
            let target = try dragTarget(panel, x, top)
            let point = NSPoint(x: x, y: panel.frame.height - top)
            target.mouseDown(with: event(.leftMouseDown, in: panel, at: point, clicks: 2))
            target.mouseUp(with: event(.leftMouseUp, in: panel, at: point, clicks: 2))
            try await Task.sleep(for: .milliseconds(160))
        }
        let originalSize = first.frame.size
        for size in [NSSize(width: 720, height: 390), first.contentMinSize] {
            try await resize(first, size.width, size.height, "timer-\(Int(size.width))")
            let controls = ["timer-toggle-" + timerID.uuidString, "timer-remaining-" + timerID.uuidString,
                            "timer-start", "timer-preset-25"]
            try StateMachineCheck.require(controls.allSatisfy { name in
                guard let frame = rect(first, name) else { return false }
                return !frame.isEmpty && first.frame.contains(frame)
            }, "The complete timer and editor fit at \(size)", &checks)
        }
        let minimum = first.frame.size
        for pinned in [false, true, false] {
            let title = try dragTarget(first, 80, 17)
            let name = pinned ? model.settings.commandBarLanguage.text("置顶", "Pin") : model.settings.commandBarLanguage.text("取消置顶", "Unpin")
            guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 80, y: minimum.height - 17),
                modifierFlags: [], timestamp: 0, windowNumber: first.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1),
                let menu = title.menu(for: event), menu.indexOfItem(withTitle: name) >= 0 else {
                throw AppError.message("Missing pin action in the card menu")
            }
            menu.performActionForItem(at: menu.indexOfItem(withTitle: name))
            try await Task.sleep(for: .milliseconds(100))
            try StateMachineCheck.require(first.level == (pinned ? .floating : .normal) && first.frame.size == minimum,
                "Changing pin state does not resize the timer", &checks)
        }
        try await press(first, "timer-toggle-" + timerID.uuidString)
        try StateMachineCheck.require(model.sideTasks.first(where: { $0.id == timerID })?.pausedSeconds != nil,
            "The timer remains interactive at minimum size", &checks)
        model.timerAction(timerID, action: "toggle")
        try await doubleClick(first, 80, 17)
        try StateMachineCheck.require(first.frame.size == originalSize && first.level == .normal,
            "Double-click restores the timer without pinning it again", &checks)
        try await GenerativeLatencyCheck.capture(first, to: URL(fileURLWithPath: "/tmp/orvlet-reflow-timer-restored.png"))
        var form = SideTask(kind: .workspace, title: "Print estimate")
        form.markup = try TaskForm(inputs: [
            .init(key: "copies", label: "Copies", kind: "number"),
            .init(key: "pages", label: "Pages", kind: "number")
        ], outputs: [.init(key: "estimate", label: "Estimated cost")],
            buttons: [.init(action: "estimate", label: "Calculate")], compactKey: "estimate").markup()
        form.markup?.css += ".calm-form{width:100%;min-height:230px}"
        form.liveValues = ["estimate": "$48.00", "pages": "32"]
        var music = SideTask(kind: .web, title: "Clair de lune")
        music.listening = true
        music.musicQueue = MusicQueue(upcoming: ["Arabesque No. 1", "Rêverie", "La fille aux cheveux de lin", "Reflets dans l’eau", "Estampes", "Prélude"].enumerated().map {
            MusicTrack(id: String($0.offset), title: $0.element, subtitle: "Claude Debussy")
        })
        model.musicPlayback[music.id] = MusicPlayback(["hasMedia": true, "artist": "Claude Debussy",
            "seekable": true, "duration": 284.0, "currentTime": 68.0])
        let timerTool = SideTask(kind: .timer, title: "Timers", timerToolLauncher: true)
        let entries = ["Dough", "Oven", "Coffee", "Tea", "Rest"].map {
            SideTask(kind: .timer, title: $0, pausedSeconds: 300, duration: 300)
        }
        let answer = """
        研究团队观察了不同光照条件下的叶片生长。光照充足时，幼苗长出了更多叶片。每天缩短两小时光照，叶片展开的速度也随之下降。

        研究人员同时记录了土壤湿度和室内温度。下一步可以单独改变温度，看看光照时长与生长速度之间的关系是否依然成立。
        """
        let reader = SideTask(kind: .result, title: "摘要", reading: ReadingContent(
            intent: .summary, prompt: "总结", messageID: UUID(), answer: answer, phase: .complete))
        let fixtures = [form, music, reader, timerTool] + entries
        model.sideTasks += fixtures
        defer {
            for item in fixtures {
                windows.dismiss(item.id, returning: false)
                model.detachedIDs.remove(item.id)
                model.sideTasks.removeAll { $0.id == item.id }
            }
        }
        let formPanel = try open(form.id)
        try await Task.sleep(for: .milliseconds(260))
        guard let formHost = formPanel.contentView, let formView = web(formHost) else {
            throw AppError.message("Missing floating form")
        }
        for _ in 0..<50 {
            if (try? await formView.evaluateJavaScript("!!document.querySelector('input')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        _ = try await formView.evaluateJavaScript("document.querySelector('input').value='12'")
        try await resize(formPanel, formPanel.contentMinSize.width, formPanel.contentMinSize.height, "form-small")
        let editable = try await formView.evaluateJavaScript("""
            (() => {
                const fields = [...document.querySelectorAll('#surface input')];
                const button = document.querySelector('button[data-action="estimate"]');
                if (fields.length !== 2 || fields[0].value !== '12' || !button ||
                    document.querySelector('[data-bind="estimate"]')?.innerText !== '$48.00') return false;
                return [...fields, button].every(node => {
                    node.scrollIntoView({block:'center'});
                    const r = node.getBoundingClientRect();
                    return r.width > 0 && r.height > 0 && document.elementFromPoint(r.x+r.width/2, r.y+r.height/2) === node;
                });
            })()
            """) as? Bool
        try StateMachineCheck.require(web(formHost) === formView && editable == true,
            "At minimum size the full form keeps its draft, result and reachable controls", &checks)
        for width in [320, 760, 320] {
            try await resize(formPanel, CGFloat(width), 330, "form-\(width)")
            let reflow = try await formView.evaluateJavaScript("""
                (() => {
                    const box = s => document.querySelector(s).getBoundingClientRect();
                    const a = box('.calm-result'), b = box('.calm-fields'), surface = document.querySelector('#surface');
                    return document.querySelector('input').value === '12' && innerWidth === \(width)
                        && surface.scrollWidth <= surface.clientWidth + 1 &&
                        (innerWidth > 600 ? b.left >= a.right && a.width > 210 : b.top >= a.bottom);
                })()
                """) as? Bool
            try StateMachineCheck.require(reflow == true, "A \(width)pt form reflows without losing its draft", &checks)
        }
        let player = try open(music.id)
        let playerSize = player.frame.size
        for size in [player.contentMinSize, NSSize(width: 882, height: player.contentMinSize.height)] {
            try await resize(player, size.width, size.height, "player-\(Int(size.width))")
            guard let play = rect(player, "music-playback"), let volume = rect(player, "music-volume"),
                  let host = player.contentView, let parent = host.superview else {
                throw AppError.message("Missing full music controls")
            }
            let point = player.convertPoint(fromScreen: NSPoint(x: play.midX, y: play.midY))
            let hit = host.hitTest(parent.convert(point, from: nil))
            try StateMachineCheck.require(player.frame.contains(play) && player.frame.contains(volume) &&
                rect(player, "music-queue") != nil && rect(player, "music-seek") != nil &&
                hit != nil && !(hit is WindowDragArea.DragView),
                "The full player keeps playback, volume, seeking and queue at \(size)", &checks)
        }
        try await doubleClick(player, 80, 17)
        try StateMachineCheck.require(player.frame.size == playerSize && rect(player, "music-playback") != nil &&
            model.sideTasks.first(where: { $0.id == music.id })?.opensSourceByDefault == false,
            "Double-click restores the player and stays on the same card", &checks)
        for width in [350, 760, 350] {
            try await resize(player, CGFloat(width), 400, "music-\(width)")
            guard let play = rect(player, "music-playback"), let queue = rect(player, "music-queue") else {
                throw AppError.message("Player controls missing after resize")
            }
            try StateMachineCheck.require(width > 600 ? queue.minX > play.maxX : queue.maxY < play.minY,
                "Queue follows the available width in a \(width)pt player", &checks)
            for _ in 0..<2 {
                try await press(player, "music-queue")
                let after = rect(player, "music-playback")
                try StateMachineCheck.require(after == play && rect(player, "music-queue") == queue,
                    "Queue disclosure keeps its header and playback button fixed at \(width)pt \(play) -> \(String(describing:after))", &checks)
            }
        }
        model.settings.appearance = .dark
        model.detachTask(timerTool.id, at: first.frame.origin)
        guard let timers = windows.panel(for: timerTool.id) else { throw AppError.message("Missing floating Timer tool") }
        try await resize(timers, 720, 370, "timers-wide")
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        // The list is one draggable-surface exclusion. Each editor control has its own.
        let exclusions = descendants(timers.contentView!).compactMap { $0 as? WindowDragArea.DragView }.flatMap(\.excludedRects)
        guard let list = exclusions.first(where: { $0.height >= 5 * 44 && $0.width > 200 }),
              let editor = exclusions.first(where: { $0.minX > list.maxX && $0.height >= 38 })
        else { throw AppError.message("Missing timer list or editor hit regions: " + String(describing: exclusions)) }
        try StateMachineCheck.require(list.maxY < timers.frame.height - 34 && editor.maxX < timers.frame.width,
            "A wide timer window fits five rows alongside its editor", &checks)
        let toggles = entries.map { "timer-toggle-" + $0.id.uuidString }
        let rowFrames = toggles.compactMap { rect(timers, $0) }
        guard let last = toggles.last else { throw PipelineFailure.execution }
        try await press(timers, last)
        try StateMachineCheck.require(rowFrames.count == entries.count && toggles.compactMap { rect(timers, $0) } == rowFrames
            && model.sideTasks.first(where: { $0.id == entries.last?.id })?.deadline != nil,
            "Resuming the last countdown does not swap its position with another row", &checks)
        try await press(timers, last)
        let historyA = try model.startTimerFromTool(seconds: 120, title: "Drying", windowID: timerTool.id)
        let historyB = try model.startTimerFromTool(seconds: 180, title: "Cooling", windowID: timerID)
        model.timerAction(historyA, action: "stop")
        model.timerAction(historyB, action: "stop")
        try await resize(first, 420, 370, "sibling-history")
        let other = rect(first, "timer-history")
        let local = rect(timers, "timer-history")
        try await press(timers, "timer-history")
        try StateMachineCheck.require(local != nil && other != nil && rect(first, "timer-history") == other
            && rect(timers, "timer-history") == local && rect(timers, "timer-restart-" + historyA.uuidString) != nil
            && rect(first, "timer-restart-" + historyB.uuidString) == nil,
            "History expands in its own window only, without moving either header", &checks)
        try await press(timers, "timer-history")
        model.sideTasks.removeAll { $0.id == historyA || $0.id == historyB }
        model.returnToCapsule(timerTool.id)
        let readingPanel = try open(reader.id)
        try await resize(readingPanel, 920, 360, "reading-wide")
        guard let host = readingPanel.contentView,
              let body = descendants(host).compactMap({ $0 as? NSTextView }).first(where: { $0.string == answer }) else {
            throw AppError.message("Missing detached reading text")
        }
        let text = body.convert(body.bounds, to: host)
        try StateMachineCheck.require(text.width <= 720 && text.width >= 640 && abs(text.midX - host.bounds.midX) < 12,
            "Long lines stay in a centered reading column", &checks)
    }
}
#endif
