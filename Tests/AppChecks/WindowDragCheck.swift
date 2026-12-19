#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum WindowDragCheck {
    static func run() async throws -> [String] {
        var checks: [String] = []
        let suite = "orvlet-window-drag-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.autoAdapt = false
        model.settings.reduceMotion = true
        // This gesture moves the floating shell. EdgeStripCheck covers docking.
        model.settings.capsuleMode = .floating
        model.settings.compactLayout = .vertical
        model.settings.appearance = .light
        model.settings.commandBarLanguage = .english
        var task = SideTask(kind: .web, title: "Best of lofi hip hop 2021 ✨ [beats to relax/study to]")
        task.listening = true
        task.prefersSource = false
        task.playing = true
        task.sourceURL = "https://www.youtube.com/watch?v=abcdefghijk"
        task.musicQueue = MusicQueue(current: MusicTrack(id: "abcdefghijk", title: task.title, subtitle: "Lofi Girl"))
        model.sideTasks = [task, SideTask(kind: .result, title: "Time.is 03:27")]
        model.musicPlayback[task.id] = MusicPlayback([
            "hasMedia": true, "seekable": true, "playing": true, "duration": 22257.0, "currentTime": 37.0,
            "title": task.title, "artist": "Lofi Girl", "volume": 1.0,
        ])
        // Render a local playback state without restoring or loading a real source.
        model.selectedTaskID = task.id
        model.collapsed = false
        let anchor = NSRect(x: -15000, y: -15000, width: model.compactSize.width, height: model.compactSize.height)
        model.shellLayout = ShellLayout.place(anchor: anchor, content: model.shellContentSize, orientation: .vertical,
            screen: NSRect(x: -18000, y: -18000, width: 5000, height: 5000), edge: .left)
        // The rail can remain anchored at the bottom after expanding/repositioning.
        model.shellLayout.compact.origin.y = model.shellLayout.frame.minY
        let focus = BackgroundFocusCheck()
        let panel = ShellPanel(contentRect: model.shellLayout.frame, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        var moveStates: [Bool] = []
        panel.onMoveInteraction = { moveStates.append($0) }
        defer {
            panel.orderOut(nil)
            model.browser.dispose()
            model.taskRuntime.stopAll()
        }
        let host = NSHostingView(rootView: ContentView(model: model))
        panel.contentView = host
        panel.orderBack(nil)
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        try FloatingTaskWindowsCheck.hover(panel,true)
        try await Task.sleep(for:.milliseconds(100))
        host.layoutSubtreeIfNeeded()
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-window-drag-light.png")
        func hit(_ x: CGFloat, _ y: CGFloat) -> NSView? {
            let local = NSPoint(x: x, y: host.isFlipped ? y : host.bounds.height - y)
            return host.hitTest(host.convert(local, to: host.superview))
        }
        let rail = model.shellLayout.localCompact, strip = model.floatingStrip
        guard strip.count == 2 else { throw AppError.message("Expected two floating task rows") }
        let first = strip.row(0), second = strip.row(1)
        let above = rail.minY / 2
        let blankPoints: [(String, CGFloat, CGFloat)] = [
            ("music left margin", 7, 100), ("music right margin", 320, 100),
            ("title and artist gap", 180, 94), ("below artist", 180, 116),
            ("between timestamps", 165, 145), ("above transport", 165, 162),
            ("transport left gap", 90, 190), ("transport right gap", 240, 190),
            ("below transport", 165, 212), ("rail above tasks", rail.midX, above),
            ("rail left margin", rail.minX + first.minX / 2, rail.minY + first.midY),
            ("rail right margin", rail.maxX - first.minX / 2, rail.minY + first.midY),
            ("between task rows", rail.midX, rail.minY + (first.maxY + second.minY) / 2),
            ("below task rows", rail.midX, rail.minY + (second.maxY + strip.toolbar.minY) / 2),
        ]
        for (name, x, y) in blankPoints {
            let view = hit(x, y)
            try StateMachineCheck.require(
                (view as? WindowDragArea.DragView).map { $0.allowsWindowDrag && $0.onOutsideDrop == nil } == true,
                "Window dragging owns " + name, &checks)
        }
        // Dispatch only to the offscreen test view. No system mouse or focus events.
        guard let drag = hit(rail.midX, above) as? WindowDragArea.DragView else { throw AppError.message("Missing rail drag") }
        let origin = panel.frame.origin
        let start = host.convert(NSPoint(x: rail.midX, y: host.isFlipped ? above : host.bounds.height - above), to: nil)
        func event(_ type: NSEvent.EventType, _ location: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        guard let title = hit(85, 15) as? WindowDragArea.DragView,
              let menu = title.menu(for: event(.rightMouseDown, title.convert(.zero, to: nil))) else {
            throw AppError.message("Missing context menu on the rendered card title")
        }
        try StateMachineCheck.require(menu.items.filter { $0.title == "Open chat" }.count == 1
            && menu.items.first?.title == "Open chat" && menu.items.last?.title == "Move to Trash"
            && menu.items.dropLast().last?.isSeparatorItem == true && title.onDoubleClick != nil && title.allowsWindowDrag,
            "The card title has one conversation entry and keeps double-click and dragging", &checks)
        menu.performActionForItem(at: 0)
        try StateMachineCheck.require(model.conversationTaskID == task.id && model.conversationHistoryVisible && model.commandPanelVisible,
            "The card menu opens the selected project's transcript and composer", &checks)
        model.selectChat(false)
        drag.mouseDown(with: event(.leftMouseDown, start))
        drag.mouseDragged(with: event(.leftMouseDragged, start.offsetBy(dx: 2, dy: 1)))
        try StateMachineCheck.require(panel.frame.origin == origin, "Click jitter does not move the shell", &checks)
        drag.mouseDragged(with: event(.leftMouseDragged, start.offsetBy(dx: 23, dy: 17)))
        drag.mouseUp(with: event(.leftMouseUp, start))
        try StateMachineCheck.require(panel.frame.origin == origin.offsetBy(dx: 23, dy: 17) && moveStates == [true, false],
            "Dragging rail whitespace moves the whole shell by the pointer delta", &checks)
        for (name, x, y) in [("playback", 164.0, 190.0), ("seek slider", 160, 128), ("queue toggle", 90, 239),
            ("repeat", 30, 185), ("previous", 115, 185), ("next", 213, 185), ("volume", 298, 185)] {
            try StateMachineCheck.require(hit(x, y) != nil && !(hit(x, y) is WindowDragArea.DragView),
                "Music \(name) keeps its own hit region", &checks)
        }
        let row = hit(rail.minX + first.midX, rail.minY + first.midY) as? WindowDragArea.DragView
        try StateMachineCheck.require(row?.onOutsideDrop != nil && row?.identifier?.rawValue == task.id.uuidString,
            "Task row keeps task dragging separate from window movement", &checks)
        model.settings.appearance = .dark
        try await Task.sleep(for: .milliseconds(100))
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-window-drag-dark.png")
        // Resize and expand the queue: the exclusion mask must follow live layout.
        model.sideTasks[0].musicQueue?.upcoming = [MusicTrack(id: "bcdefghijkl", title: "Evening study")]
        model.musicQueueExpanded.insert(task.id)
        let larger = NSRect(x: -16000, y: -16000, width: 576, height: 340)
        model.shellLayout = ShellLayout(frame: larger,
            compact: NSRect(x: larger.maxX - 136, y: larger.minY, width: 136, height: model.compactSize.height),
            content: NSRect(x: larger.minX, y: larger.minY, width: 440, height: 340), edge: .left)
        panel.setFrame(larger, display: false)
        // Wait for both the resized controls and their SwiftUI anchor preferences.
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
            if let play = hit(220, 185), !(play is WindowDragArea.DragView),
               let queue = hit(100, 270), !(queue is WindowDragArea.DragView),
               hit(220, 320) is WindowDragArea.DragView { break }
        }
        try StateMachineCheck.require(hit(220, 185) != nil && !(hit(220, 185) is WindowDragArea.DragView),
            "Playback exclusion follows a resized card", &checks)
        try StateMachineCheck.require(hit(100, 270) != nil && !(hit(100, 270) is WindowDragArea.DragView),
            "Expanded queue retains scrolling, track selection and reordering input", &checks)
        try StateMachineCheck.require(hit(220, 320) is WindowDragArea.DragView,
            "Extra space below an expanded queue remains draggable", &checks)
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-window-drag-queue.png")
        panel.orderOut(nil)
        try StateMachineCheck.require(!focus.tookFocus && !NSApp.isActive && !panel.isVisible,
            "Drag checks leave desktop focus and visible windows unchanged", &checks)
        checks += try PresentationPreferenceCheck.run()
        checks += try await FloatingTaskWindowsCheck.run()
        checks += try await EverydayCardCheck.run()
        return checks
    }
}

private extension NSPoint {
    func offsetBy(dx: CGFloat, dy: CGFloat) -> NSPoint { NSPoint(x: x + dx, y: y + dy) }
}
#endif
