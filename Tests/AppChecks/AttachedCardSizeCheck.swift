#if DEBUG
import AppKit
import SwiftUI
import WebKit

/// Drive an old, minimum-height project through a real capsule and WebKit viewport.
@MainActor
enum AttachedCardSizeCheck {
    static func run() async throws -> [String] {
        var checks: [String] = []
        func check(_ value: Bool, _ name: String) throws {
            try StateMachineCheck.require(value, name, &checks)
        }
        let focus = BackgroundFocusCheck()
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        model.settings = AppSettings()
        model.settings.appearance = .light
        model.settings.theme = .sky
        model.settings.autoAdapt = false
        model.settings.reduceMotion = true
        model.settings.capsuleMode = .edge
        model.edgeParking = EdgeParking(edge: .right, position: 0.57)
        let project = UUID()
        let program = CardProgram(html: """
            <main><svg viewBox="0 0 360 225" aria-label="Orbit">
              <g fill="none" stroke="#95bbc9" stroke-opacity=".64">
                <ellipse cx="180" cy="112" rx="95" ry="52"/>
                <ellipse cx="180" cy="112" rx="157" ry="89"/>
              </g>
              <circle cx="180" cy="112" r="24" fill="#ffdea0"/>
              <circle cx="85" cy="112" r="9" fill="#aacfd4"/>
              <circle cx="291" cy="49" r="12" fill="#ffae99"/>
            </svg></main>
            """, script: "", css: """
            main{position:absolute;inset:0;padding:0;background:linear-gradient(135deg,#1d3d55,#102235)}
            svg{display:block;width:100%;height:100%}
            """, checks: [.init(selector: "svg", visual: true)])
        var surface = TaskSurface(title: "轨道图", markup: try program.markup(), fields: [], actions: [], state: [:])
        surface.markup.height = 100
        try model.commitTaskSurface(surface, id: project, ticket: nil)
        var short = SideTask(kind: .result, title: "展览地址")
        short.markup = CardMarkup(html: "<p>East wing, room 205</p>", compactHTML: "Gallery", css: "", height: 100)
        model.sideTasks.append(short)
        model.taskOrder = [project, short.id]
        model.collapse()
        model.pointerChanged(true)
        let screen = NSRect(x: -18000, y: -18000, width: 1280, height: 800)
        let delegate = AppDelegate(model: model)
        delegate.capsuleDisplays = { [PresentationDisplay(frame: screen, visible: screen, identifier: "studio")] }
        let panel = ShellPanel(contentRect: delegate.restoredCompactFrame(),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let host = NSHostingView(rootView: ContentView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        delegate.panel = panel
        panel.delegate = delegate
        model.onResize = { [weak delegate] in delegate?.resize(to: $0, in: screen) }
        delegate.resize(to: model.windowSize, in: screen)
        panel.orderBack(nil)
        defer {
            model.onResize = nil
            panel.orderOut(nil)
        }
        func settle(_ ms: Int = 140) async throws {
            try await Task.sleep(for: .milliseconds(ms))
            host.layoutSubtreeIfNeeded()
        }
        func send(_ type: NSEvent.EventType, _ point: NSPoint, count: Int = 1, flags: NSEvent.ModifierFlags = []) {
            panel.sendEvent(NSEvent.mouseEvent(with: type, location: panel.convertPoint(fromScreen: point),
                modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: count, pressure: 1)!)
        }
        func click(_ id: UUID) async throws {
            let row = model.capsuleTarget(for: id)
            let point = NSPoint(x: row.midX, y: row.midY)
            send(.leftMouseDown, point)
            send(.leftMouseUp, point)
            try await settle()
            try check(model.selectedTaskID == id && !model.collapsed, "A capsule opens the requested attached card")
        }
        func viewport() async throws -> NSSize {
            guard let page = GoalProtocolCheck.web(host), let measurements = try await page.evaluateJavaScript(
                "[innerWidth,innerHeight,document.querySelector('svg')?.clientHeight]") as? [Double],
                measurements.count == 3, measurements[1] == measurements[2] else {
                throw AppError.message("The graphic did not fill its web viewport")
            }
            return NSSize(width: measurements[0], height: measurements[1])
        }
        func resize(at point: NSPoint, by delta: NSPoint, cancel: Bool = false, flags: NSEvent.ModifierFlags = []) async throws {
            let end = NSPoint(x: point.x + delta.x, y: point.y + delta.y)
            send(.leftMouseDown, point, flags: flags)
            send(.leftMouseDragged, end, flags: flags)
            try await settle(65)
            if cancel {
                let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}",
                    charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
                (panel.firstResponder as? AttachedCardResizeArea.Area)?.keyDown(with: escape)
            }
            send(.leftMouseUp, end, flags: flags)
            try await settle(200)
        }
        func freeCorner() -> NSPoint {
            let layout = model.shellLayout
            return NSPoint(x: layout.corner.right ? layout.content.minX + 9 : layout.content.maxX - 9,
                           y: layout.corner.top ? layout.content.minY + 9 : layout.content.maxY - 9)
        }
        try await settle()
        try await click(project)
        try await GoalProtocolCheck.waitFor {
            guard let page = GoalProtocolCheck.web(host) else { return false }
            return try await page.evaluateJavaScript("!!document.querySelector('svg')") as? Bool == true
        }
        try await settle(260)
        let original = model.shellLayout.content
        let initial = try await viewport()
        let middle = panel.convertPoint(fromScreen: NSPoint(x: original.midX, y: original.midY))
        guard let hit = host.hitTest(host.superview?.convert(middle, from: nil) ?? middle),
              let page = GoalProtocolCheck.web(host) else { throw AppError.message("Missing document hit area") }
        try check(hit === page || hit.isDescendant(of: page), "WebKit receives clicks in the graphic away from the resize edges")
        try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-edge-attached.png"))
        try check(initial.height >= 200 && initial.width / initial.height <= 1.8,
                  "An old 100-point graphic opens with a usable aspect ratio, measured \(initial)")
        _ = try await page.evaluateJavaScript("""
            const caption = document.createElement("small");
            caption.textContent = "Orbit";
            document.body.append(caption);
            """)
        try await settle(260)
        try check(model.shellLayout.content == original && model.measuredProjects[project] == initial.height,
                  "A normal-flow caption does not shrink a viewport-sized graphic to the caption's height")
        do {
            let resize = model.onResize
            var resizes = 0
            model.onResize = { size in resizes += 1; resize?(size) }
            for extra:CGFloat in [1,0,145,1,0] {
                model.measureAttachedProject(project, height:initial.height + extra, viewport:false)
            }
            try await settle(160)
            model.onResize = resize
            try check(resizes == 0 && model.shellLayout.content == original,
                      "Transient height spikes and one-point rounding cannot move the visible card")
        }
        _ = try await page.evaluateJavaScript("document.querySelector('small').remove()")
        let strip = model.shellLayout.compact
        try FloatingTaskWindowsCheck.hover(panel, true)
        try await settle()
        try await resize(at: freeCorner(), by: NSPoint(x: -120, y: -75))
        let enlarged = model.shellLayout.content
        let enlargedPage = try await viewport()
        try check(enlarged.width == original.width + 120 && enlarged.height == original.height + 75 &&
                  model.shellLayout.compact == strip && original.maxX == enlarged.maxX && original.maxY == enlarged.maxY &&
                  enlargedPage.width == initial.width + 120 && enlargedPage.height == initial.height + 75,
                  "Dragging a free corner reflows WebKit without moving the dock \(original) → \(enlarged), \(initial) → \(enlargedPage)")
        try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-edge-resized.png"))
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-edge-resize-chrome.png")
        model.measureAttachedProject(project, height: 116, viewport: false)
        try await settle()
        try check(model.shellLayout.content == enlarged && model.resizingCard == nil &&
                  AttachedCardSize.load(model.preferences)[project] == enlarged.size,
                  "A late layout report leaves the user's stored size alone")
        try await resize(at: NSPoint(x: enlarged.minX + 2, y: enlarged.midY), by: NSPoint(x: 65, y: 13), cancel: true)
        try check(model.shellLayout.content == enlarged && model.activeInteractions == 0,
                  "Escape cancels a resize and releases tracking")
        try await click(short.id)
        try await settle(200)
        try check(model.shellLayout.content.size == NSSize(width: 328, height: 130) && original.height > 130,
                  "An ordinary one-line result retains its small automatic height")
        try await click(project)
        try await settle(230)
        try check(model.shellLayout.content == enlarged, "A card remembers its size after switching to another result")
        let corner = freeCorner()
        let local = panel.convertPoint(fromScreen: corner)
        let handle = host.hitTest(host.superview?.convert(local, from: nil) ?? local)
        try check(handle is AttachedCardResizeArea.Area, "The resize corner is reachable after reopening the card")
        send(.leftMouseDown, corner)
        send(.leftMouseUp, corner)
        send(.leftMouseDown, corner, count: 2)
        send(.leftMouseUp, corner, count: 2)
        try await settle(260)
        let saved = AttachedCardSize.load(model.preferences)[project]
        try check(model.shellLayout.content == original && saved == nil,
                  "Double-clicking the resize corner restores automatic fitting")
        try await resize(at: freeCorner(), by: NSPoint(x: -72, y: -4), flags: .shift)
        let scaled = try await viewport()
        try check(abs(scaled.width / scaled.height - 1.6) < 0.01 && scaled.width == initial.width + 72,
                  "Shift-drag preserves the graphic aspect ratio without scaling its title")
        model.collapse()
        model.settings.capsuleMode = .floating
        try await settle()
        try await click(project)
        try await settle(240)
        let floating = model.shellLayout
        let horizontal = floating.corner.right ? -1.0 : 1.0
        try await resize(at: NSPoint(x: freeCorner().x + 7 * horizontal, y: floating.content.midY),
                         by: NSPoint(x: horizontal * 64, y: 25))
        try check(model.shellLayout.content.width == floating.content.width + 64 &&
                  model.shellLayout.content.height == floating.content.height && model.shellLayout.compact == floating.compact,
                  "Dragging a floating card's outer edge changes only the width")
        try await resize(at: freeCorner(), by: NSPoint(x: horizontal * 1600, y: floating.corner.top ? -1200 : 1200))
        try check(model.shellLayout.compact == floating.compact && screen.contains(panel.frame),
                  "Dragging past a display edge stops before shifting the floating strip")
        try check(!focus.tookFocus, "Attached cards stay offscreen without taking focus")
        return checks
    }
}
#endif
