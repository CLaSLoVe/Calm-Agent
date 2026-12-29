import AppKit
import QuartzCore
import SwiftUI

/// One bounded wait for independent, optional cleanup. Document persistence
/// always runs in applicationWillTerminate, including after a missed reply.
@MainActor
final class TerminationWait {
    private var pending = Set<UUID>()
    private var timer: Timer?
    private var reply: (() -> Void)?
    private var started = false

    func begin() -> () -> Void {
        let id = UUID()
        pending.insert(id)
        return { [weak self] in
            guard let self, pending.remove(id) != nil, pending.isEmpty else { return }
            finish()
        }
    }

    func decision(timeout: TimeInterval = 2, reply: @escaping () -> Void) -> NSApplication.TerminateReply {
        guard !started else { return self.reply == nil ? .terminateNow : .terminateLater }
        started = true
        guard !pending.isEmpty else { return .terminateNow }
        self.reply = reply
        // AppKit changes run loop mode while awaiting a termination reply.
        // An ordinary Task.sleep on the main actor may never resume there.
        let timer = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        return .terminateLater
    }

    private func finish() {
        guard let reply else { return }
        self.reply = nil
        timer?.invalidate()
        timer = nil
        pending.removeAll()
        reply()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model: AppModel
    override convenience init() {
        #if DEBUG
            if let isolated = DebugHarness.pipelineModel() { self.init(model: isolated); return }
        #endif
        self.init(model: AppModel())
    }
    init(model: AppModel, termination: TerminationWait? = nil) {
        self.model = model
        self.termination = termination ?? TerminationWait()
        super.init()
    }
    var reminderPanel: NSPanel?
    lazy var answerWindow = AnswerPreviewWindow(model: model)
    private var activityStrip: UserActivityStrip?
    var panel: ShellPanel!
    private var lastRevealSource: CGRect?
    private var lastOrientation: CompactLayout?
    private var wasPinned = false
    private var lastContentSize: NSSize?
    var ambientFrame: NSRect { model.shellLayout.compact }
    var capsuleDisplays: () -> [PresentationDisplay] = { PresentationDisplay.connected }
    private var parking: CapsuleParking?
    private var compactDisplay: PresentationDisplay?
    private var compactHome: NSRect?
    private var lastDockEdge: CapsuleEdge?
    private var dockMove: (parking: EdgeParking, display: PresentationDisplay, displays: [PresentationDisplay], offset: CGFloat, point: NSPoint)?
    private var lastShowingWeb = false
    private var outsideMonitor: Any?
    private var localMonitor: Any?
    var statusItem: NSStatusItem!
    var settingsWindow: NSWindow?
    weak var settingsOwner: AppModel?
    var commandPanel: ShellPanel?
    var previousApplication: NSRunningApplication?
    private var shortcutOpenedPanel = false
    lazy var shortcut = GlobalShortcut { [weak self] event in
        guard let self else { return }
        switch event {
        case .down:
            // A submitted bar can still be visible during its dismissal animation.
            shortcutOpenedPanel = !model.commandPanelVisible || model.commandThinking
            if shortcutOpenedPanel {
                #if FERRILA_TRACELAB
                if model.settings.shortcut == .optionSpace { model.traceLab.session?.invoke() }
                #endif
                model.selectChat(true, automatic:true)
            } else if let display = model.pointerDisplay, let window = commandPanel, !display.owns(window.frame) {
                shortcutOpenedPanel = true
                #if FERRILA_TRACELAB
                if model.settings.shortcut == .optionSpace { model.traceLab.session?.invoke() }
                #endif
                placeCommandPanel(on: display)
                if !model.isLiveTest { window.makeKeyAndOrderFront(nil) }
                model.commandFocusRequest += 1
            }
        case .tap:
            if !shortcutOpenedPanel { model.hideCommandPanel() }
        case .hold:
            if model.commandPanelVisible && !model.commandThinking {
                if model.conversationHistoryVisible && model.conversationTaskID == nil { model.selectChat(true) }
                model.voiceInput.begin()
            }
        case .release: model.voiceInput.end()
        }
    }
    private var programmaticResizeCount = 0
    private var userResizeActive = false
    private var displayRefreshPending = false
    private var moveOrigin: NSPoint?
    private var userMoveActive: Bool { moveOrigin != nil }
    private var moveInterruptedAnimation = false
    private let shellMotion = CalmMotionDriver()
    private let stackFade = CalmMotionDriver()
    private let commandFade = CalmMotionDriver()
    private let commandResize = CalmMotionDriver()
    private let settingsFade = CalmMotionDriver()
    private var targetShellLayout: ShellLayout?
    private var targetCommandFrame: NSRect?
    private var finishedLaunching = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !finishedLaunching else { return }
        finishedLaunching = true
        #if DEBUG
            NSApp.setActivationPolicy(CommandLine.arguments.contains("--background-checks") ? .prohibited : .accessory)
            if DebugHarness.beforeWindows(self) { return }
        #else
            NSApp.setActivationPolicy(.accessory)
        #endif
        let home = restoredCompactFrame()
        let size = home.size
        panel = ShellPanel(
            contentRect: home,
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = FerrilaEdition.name
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.onMoveInteraction = { [weak self] in self?.windowMoveChanged($0) }
        let hosting = CardHostingView(rootView: ContentView(model: model))
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.layer?.cornerRadius = 9
        container.layer?.cornerCurve = .continuous
        container.addSubview(hosting)
        panel.contentView = container
        activityStrip = UserActivityStrip(model: model)
        installDismissalMonitors()
        model.onRemindersChanged = { [weak self] in self?.presentReminders() }
        model.onAnswerPreviewChanged = { [weak self] in self?.answerWindow.update() }
        model.commandSubmissionDisplay = { [weak self] in
            self?.commandPanel?.screen.map { PresentationDisplay(frame: $0.frame, visible: $0.visibleFrame) }
        }
        model.onResize = { [weak self] size in self?.resize(to: size) }
        model.onEdgeMove = { [weak self] in self?.moveEdgeStrip($0) }
        model.onStackOpacity = { [weak self] value in
            guard let self, !self.panel.ignoresMouseEvents else { return }
            self.fade(self.panel, to: value, using: self.stackFade, duration: value == 1 ? 0.12 : 0.25)
        }
        model.refreshStackAttention()
        model.onHide = { [weak self] in self?.showShell(false) }
        model.onShow = { [weak self] in self?.showPet() }
        model.onSettings = { [weak self] in self?.showSettings() }
        model.onModelSettings = { [weak self] in self?.openSettings(tab: 1) }
        model.onSetup = { [weak self] in self?.showSetup() }
        model.reservedWindowFrames = { [weak self] in
            guard let self else { return [] }
            var frames = [self.targetShellLayout?.frame, self.compactHome].compactMap { $0 }
            let windows: [NSWindow?] = [self.reminderPanel, self.commandPanel, self.settingsWindow, self.answerWindow.panel,
                                        self.activityStrip?.details]
            for case let window? in windows where window.isVisible {
                frames.append(window.frame)
            }
            return frames
        }
        model.onCommandResize = { [weak self] _ in self?.resizeCommandPanel() }
        model.onCommandPanel = { [weak self] visible, restoreFocus in
            self?.showCommandPanel(visible, restoreFocus: restoreFocus)
        }
        model.onShortcutChanged = { [weak self] in self?.registerShortcut() }
        resize(to: model.windowSize)
        registerShortcut()
        Task { [weak self] in _ = self?.model.launchableApplications() }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        #if DEBUG
            statusItem.autosaveName = DebugHarness.selected() == nil ? "OrvletMenuBar" : "OrvletTestMenuBar"
        #else
            statusItem.autosaveName = "OrvletMenuBar"
        #endif
        statusItem.isVisible = true
        statusItem.button?.toolTip = FerrilaEdition.name
        statusItem.button?.setAccessibilityLabel(FerrilaEdition.name)
        let statusMark = NSImage(named: "StatusMark")
        statusMark?.isTemplate = true
        statusMark?.accessibilityDescription = FerrilaEdition.name
        statusItem.button?.image = statusMark
        statusItem.menu = makeStatusMenu()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let item = self?.statusItem else { return }
            Diagnostics.record(
                "status_item",
                [
                    "visible": item.isVisible,
                    "imageLoaded": item.button?.image != nil,
                    "frame": NSStringFromRect(item.button?.window?.frame ?? .zero),
                    "screenFrame": NSStringFromRect(NSScreen.main?.frame ?? .zero),
                    "reasonCode": item.isVisible ? "registered" : "hidden",
                ])
        }
        #if DEBUG
            if DebugHarness.afterWindows(self) { return }
        #endif
        if model.settings.blockAds { Task { _ = try? await AdBlocker.ruleList() } }
        model.start()
        model.restoreTaskWindows()
        model.predictionEngine.start()
        model.checkStartupReadiness()
        #if canImport(Sparkle)
        model.updates.start(model)
        #endif
        if model.docked || !model.visibleTasks.isEmpty { showShell(true) }
        if !model.isLiveTest {
            Task {
                if model.settings.mainConnection.endpoint.isConfigured { await model.readinessTask?.value }
                guard settingsWindow?.isVisible != true else { return }
                switch model.launchSetup {
                case .apiKey: openSettings(tab: 2, setup: .apiKey)
                case .permissions: openSettings(tab: 2, setup: .permissions)
                case .models: openSettings(tab: 1)
                case nil: break
                }
            }
        }
    }

    func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        for (title, action, key) in [
            ("Ask " + FerrilaEdition.name, #selector(askOrvlet), ""), ("Show cards", #selector(showPet), ""),
            (model.userText("卡片管理器", "Card Library"), #selector(showCardLibrary), ""),
            ("Settings…", #selector(showSettings), ","),
            ("Quit " + FerrilaEdition.name, #selector(quit), "q"),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    func restoredCompactFrame() -> NSRect {
        let displays = capsuleDisplays()
        if model.docked, let first = displays.first {
            let id = model.edgeParking.displayID ?? compactDisplay?.identifier ??
                CapsuleParking.restore(from: model.preferences, displays: displays, size: model.floatingCompactSize)?
                    .display(in: displays)?.identifier
            let display = displays.first { $0.identifier == id } ?? first
            compactDisplay = display
            let layout = model.edgeStrip.place(at: model.edgeParking, content: nil, in: display.visible)
            compactHome = layout.compact
            return layout.frame
        }
        let size = model.fullCompactSize
        guard let first = displays.first,
              let saved = CapsuleParking.restore(from: model.preferences, displays: displays, size: size) else {
            return compactHome ?? NSRect(origin: NSPoint(x: 42, y: 80), size: size)
        }
        let prior = compactDisplay?.identifier.flatMap { id in displays.first { $0.identifier == id } }
        let display = saved.display(in: displays) ?? prior ?? first
        parking = saved
        compactDisplay = display
        let home = ShellLayout.place(anchor: saved.anchor(on: display, size: size), content: nil,
                                     orientation: model.settings.compactLayout, screen: display.visible).compact
        compactHome = home
        return home
    }

    func refreshCapsuleDisplay() {
        guard let panel else { return }
        displayRefreshPending = userMoveActive || userResizeActive || dockMove != nil
        guard !displayRefreshPending else { return }
        let previous = compactDisplay
        _ = restoredCompactFrame()
        guard compactDisplay != previous || panel.frame != model.shellLayout.frame else { return }
        // A vanished screen sends no mouse exit for an expanded strip.
        if model.docked && compactDisplay != previous { model.edgeHover.reset() }
        shellMotion.cancel()
        targetShellLayout = nil
        lastRevealSource = nil
        resize(to: model.windowSize, immediately: true)
    }

    func resize(to size: NSSize, in visibleFrame: NSRect? = nil, immediately: Bool = false) {
        guard let panel, !userResizeActive, !userMoveActive else { return }
        programmaticResizeCount += 1
        defer { programmaticResizeCount -= 1 }
        let dock = model.docked ? model.edgeStrip : nil
        let modeChanged = (lastDockEdge != nil) != model.docked
        let edgeChanged = lastDockEdge != dock?.edge
        if modeChanged && visibleFrame == nil { _ = restoredCompactFrame() }
        lastDockEdge = dock?.edge
        let home = compactHome ?? panel.frame
        let screen = visibleFrame ?? compactDisplay?.visible ?? panel.screen?.visibleFrame ?? home
        let requested = model.shellContentSize
        var layout: ShellLayout
        if let dock {
            layout = dock.place(at: model.edgeParking, content: requested, in: screen)
            compactHome = layout.compact
        } else {
            let full: NSRect
            if let parking, let compactDisplay {
                full = parking.anchor(on: compactDisplay, size: model.fullCompactSize)
            } else {
                full = DockCorner(anchor: home, screen: screen).align(model.fullCompactSize, to: home)
            }
            let parked = ShellLayout.place(anchor: full, content: nil, orientation: model.settings.compactLayout, screen: screen).compact
            compactHome = parked
            layout = ShellLayout.place(anchor: parked, content: requested,
                                       orientation: model.settings.compactLayout, screen: screen)
            if requested == nil && model.stackDimmed {
                layout.frame = parked.stripRect(model.floatingStrip.idle)
            }
        }
        let parked = compactHome ?? layout.compact
        if model.compactRailTucked, let requested {
            let previous = targetShellLayout ?? model.shellLayout
            let card = previous.edge == nil ? layout.content : previous.content
            layout = ShellLayout.pinned(anchor: parked, detail: card, size: requested, screen: screen,
                alignToCapsule: !wasPinned)
        } else if dock == nil, !modeChanged, let target = targetShellLayout, model.shellExpanded, requested == lastContentSize,
           lastShowingWeb == model.showingWeb, lastOrientation == model.settings.compactLayout,
           target.edge == layout.edge, target.corner == layout.corner,
           target.frame.width <= screen.width - 16, target.frame.height <= screen.height - 16,
           target.compact.size == parked.size, (target.compactViewport != nil) == model.compactRailTucked {
            layout = target.fitting(screen)
        }
        if layout.edge != nil && (!shellMotion.isRunning || model.shellLayout.edge == nil) {
            lastRevealSource = model.compactSourceFrame(for: model.taskShelfVisible ? nil : model.selectedSideTask)
        }
        let stayingPinned = wasPinned && model.compactRailTucked
        wasPinned = model.compactRailTucked
        lastShowingWeb = model.showingWeb
        lastOrientation = model.settings.compactLayout
        lastContentSize = requested
        let baseMinimum = NSSize(width: dock == nil ? 44 : EdgeStripLayout.tab, height: 30)
        let minimum: NSSize
        if model.showingWeb && !model.taskShelfVisible {
            panel.styleMask.insert(.resizable)
            let chrome = layout.chromeSize
            minimum = NSSize(
                width: max(min(AppModel.minimumWebSize.width, layout.content.width) + chrome.width, layout.presentedCompact.width),
                height: max(
                    min(AppModel.minimumWebSize.height, model.windowSize.height) + chrome.height
                        + (model.feedback == nil ? 0 : model.feedbackSize.height), layout.presentedCompact.height))
        } else {
            panel.styleMask.remove(.resizable)
            minimum = baseMinimum
        }
        if targetShellLayout != layout || (!shellMotion.isRunning && panel.frame != layout.frame) {
            let start = model.shellLayout
            targetShellLayout = layout
            var duration =
                immediately || edgeChanged || dockMove != nil || model.resizingCard != nil || model.motionReduced ||
                !panel.isVisible || (stayingPinned && !shellMotion.isRunning)
                ? 0 : (layout.edge == nil ? CalmMotion.collapse : CalmMotion.expand)
            if dock != nil, start.edge == nil, layout.edge == nil { duration = min(duration, 0.16) }
            if layout.edge != nil, model.selectedSideTask?.reading != nil { duration = min(duration, 0.22) }
            if let reveal = start.reveal, (layout.edge == nil || layout.edge == start.edge) && layout.compactViewport == nil {
                let remaining = layout.edge == nil ? reveal.fraction : 1 - reveal.fraction
                duration *= sqrt(max(0, min(1, remaining)))
            }
            panel.minSize = baseMinimum
            let source = lastRevealSource
            var row: NSRect?
            if layout.edge == nil, start.edge != nil, let id = model.selectedSideTask?.id,
               let pending = model.pendingCardTrash[id], case .attached = pending.presentation, pending.phase == .arriving {
                row = model.capsuleTarget(for: id, in: layout.compact)
            }
            if duration > 0 { applyShellLayout(layout.transitioning(from: start, progress: 0, source: source, foldingInto: row)) }
            shellMotion.run(
                duration: duration, window: panel,
                update: { [weak self] t in
                    self?.applyShellLayout(layout.transitioning(from: start, progress: t, source: source, foldingInto: row))
                }, completion: { [weak panel] in panel?.minSize = minimum })
        } else if !shellMotion.isRunning {
            panel.minSize = minimum
        }
        let framed = dock == nil || model.compactRailTucked
        panel.acceptsMouseMovedEvents = !framed
        panel.hasShadow = framed
        panel.contentView?.layer?.cornerRadius = framed ? 16 : 0
    }

    private func applyShellLayout(_ layout: ShellLayout) {
        programmaticResizeCount += 1
        defer { programmaticResizeCount -= 1 }
        if panel.frame != layout.frame { panel.setFrame(layout.frame, display: true) }
        var displayed = layout
        displayed.frame = panel.frame
        if model.shellLayout != displayed { model.shellLayout = displayed }
    }
    private func fade(
        _ window: NSWindow, to opacity: Double, using driver: CalmMotionDriver,
        duration: TimeInterval, completion: @escaping () -> Void = {}
    ) {
        let start = window.alphaValue
        driver.run(
            duration: model.motionReduced ? 0 : duration, window: window,
            update: { t in
                window.alphaValue = start + (opacity - start) * t
            }, completion: completion)
    }
    private func showShell(_ visible: Bool) {
        if visible {
            guard !panel.isVisible || panel.ignoresMouseEvents else { return }
            if !panel.isVisible { panel.alphaValue = 0 }
            panel.ignoresMouseEvents = false
            panel.orderFrontRegardless()
            fade(panel, to: model.stackOpacity, using: stackFade, duration: CalmMotion.content)
        } else {
            panel.ignoresMouseEvents = true
            fade(panel, to: 0, using: stackFade, duration: CalmMotion.content) { [weak self] in
                self?.panel.orderOut(nil)
            }
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if notification.object as? NSWindow === panel { model.stackHasKeyboardFocus = true }
    }
    func windowDidResignKey(_ notification: Notification) {
        if notification.object as? NSWindow === panel { model.stackHasKeyboardFocus = false }
    }

    func moveEdgeStrip(_ move: EdgeMove) {
        switch move {
        case let .drag(start, point):
            guard model.docked, let display = compactDisplay else { return }
            if dockMove == nil {
                let anchor = model.shellLayout.compact
                let offset = model.edgeParking.edge.vertical ? start.y - anchor.midY : start.x - anchor.midX
                dockMove = (model.edgeParking, display, capsuleDisplays(), offset, point)
                model.edgeHover.moving = true
                model.controlInteraction(true)
            }
            guard let drag = dockMove else { return }
            dockMove?.point = point
            let target = PresentationDisplay.at(point, in: drag.displays) ?? display
            let next = model.edgeParking.moving(to: point, offset: drag.offset, on: target)
            if next.edge != model.edgeParking.edge { dockMove?.offset = 0 }
            guard next != model.edgeParking || target != compactDisplay else { return }
            compactDisplay = target
            model.edgeParking = next
            resize(to: model.windowSize, immediately: true)
        case .drop, .cancel:
            guard let drag = dockMove else { return }
            let release: NSPoint
            if case let .drop(point) = move {
                release = point
                model.edgeParking.save(model.preferences)
            } else {
                release = drag.point
                compactDisplay = drag.display
                model.edgeParking = drag.parking
            }
            dockMove = nil
            if displayRefreshPending { refreshCapsuleDisplay() }
            resize(to: model.windowSize, immediately: true)
            model.edgeHover.moving = false
            finishCapsuleDrag(at: release)
            model.controlInteraction(false)
        }
    }

    func finishCapsuleDrag(at point: NSPoint) {
        // Moving the panel can invalidate the old hover without generating a new entry.
        if model.docked {
            model.edgeHover.pointer(point, in: model.edgeStrip, afterDrag: true)
        } else {
            model.pointerChanged(panel.frame.contains(point))
        }
    }

    func windowMoveChanged(_ active: Bool) {
        guard active != userMoveActive else { return }
        if active {
            moveOrigin = panel.frame.origin
            moveInterruptedAnimation = shellMotion.isRunning
            shellMotion.cancel()
            if moveInterruptedAnimation { targetShellLayout = nil }
        } else {
            synchronizeWindowMove()
            if moveOrigin != panel.frame.origin { saveCapsuleDrop() }
            moveOrigin = nil
            moveInterruptedAnimation = false
        }
        model.controlInteraction(active)
        if !active {
            if displayRefreshPending { refreshCapsuleDisplay() }
            model.onResize?(model.windowSize)
        }
    }

    private func saveCapsuleDrop() {
        let home = compactHome ?? model.shellLayout.compact
        let displays = capsuleDisplays()
        let target = model.compactRailTucked ? panel.frame : model.shellLayout.compact
        let display = displays.first { $0.owns(target) } ?? displays.first { $0.owns(home) }
            ?? displays.first { $0.frame.intersects(target) } ?? compactDisplay
        guard let display else { return }
        if model.docked {
            guard !model.compactRailTucked else { return }
            compactDisplay = display
            let point = NSPoint(x: target.midX, y: target.midY)
            model.edgeParking = model.edgeParking.moving(to: point, offset: 0, on: display)
            model.edgeParking.save(model.preferences)
            return
        }
        let frame = ShellLayout.place(anchor: home, content: nil, orientation: model.settings.compactLayout,
                                      screen: display.visible).compact
        compactHome = frame
        compactDisplay = display
        parking = CapsuleParking(frame: frame, on: display)
        parking?.saveDrop(in: model.preferences)
    }

    func windowDidMove(_ notification: Notification) {
        guard notification.object as? NSWindow === panel, programmaticResizeCount == 0, !userResizeActive else { return }
        if userMoveActive {
            synchronizeWindowMove()
        } else if !shellMotion.isRunning, !model.shellLayout.frame.isEmpty, panel.frame != model.shellLayout.frame {
            // AppKit can reposition a panel on its own, including before a screen change notification.
            applyShellLayout(model.shellLayout)
        }
    }

    private func synchronizeWindowMove() {
        let delta = NSPoint(
            x: panel.frame.minX - model.shellLayout.frame.minX, y: panel.frame.minY - model.shellLayout.frame.minY)
        guard delta != .zero else { return }
        var layout = model.shellLayout.translated(x: delta.x, y: delta.y)
        layout.frame = panel.frame
        compactHome = compactHome?.offsetBy(dx: delta.x, dy: delta.y) ?? layout.compact
        model.shellLayout = layout
        targetShellLayout = moveInterruptedAnimation ? nil : layout
    }

    func dismissDetails(at point: NSPoint) {
        guard !model.menuTracking, !model.sourceIsFullscreen, model.attachmentPicker == nil else { return }
        if model.commandPanelVisible {
            if commandPanel?.frame.contains(point) == true { return }
            if model.commandThinking {
                previousApplication = nil
                return
            }
            model.hideCommandPanel(restoreFocus: false)
        }
        if model.docked && !model.compactRailTucked {
            let shell = model.shellLayout
            guard !shell.content.contains(point), !model.edgeStrip.hit(point, in: shell.compact).inside else { return }
        } else if panel.frame.contains(point) { return }
        model.taskShelfVisible = false
        if !model.pinned { model.collapse() }
    }

    private func installDismissalMonitors() {
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .leftMouseUp]) {
            [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                if event.type == .leftMouseUp {
                    self.panel.moveInteraction(false)
                    self.model.predictionEngine.scheduleAnticipation()
                    return
                }
                WindowDragArea.DragView.cancelPendingClicks()
                guard !self.model.isLiveTest else { return }
                self.dismissDetails(at: NSEvent.mouseLocation)
                self.model.predictionEngine.leaveTask()
            }
        }
        localMonitor = makeLocalDismissalMonitor()
    }

    func makeLocalDismissalMonitor() -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: [
            .leftMouseDown, .rightMouseDown, .leftMouseUp, .keyDown, .scrollWheel,
        ]) {
            [weak self] event in
            guard let self else { return event }
            if self.answerWindow.owns(event.window) {
                if event.type == .keyDown, event.keyCode == 53 {
                    self.model.dismissAnswerPreview()
                    return nil
                }
                return event
            }
            if let window = event.window, event.type == .scrollWheel || event.type == .keyDown || event.type == .leftMouseDown {
                if window === self.panel, !self.model.collapsed, !self.model.taskShelfVisible,
                   let id = self.model.selectedTaskID, let content = window.contentView,
                   self.model.shellLayout.localVisibleContent.contains(NSPoint(x: event.locationInWindow.x,
                       y: content.bounds.height - event.locationInWindow.y)),
                   event.locationInWindow.y < content.bounds.height - 32 {
                    self.model.recordPanelInteraction(id)
                } else if let id = self.model.detachedIDs.first(where: { self.model.floatingWindows.panel(for: $0) === window }),
                          event.locationInWindow.y < window.frame.height - 36 {
                    self.model.recordPanelInteraction(id)
                }
            }
            if event.type == .scrollWheel { return event }
            if event.type == .leftMouseUp {
                self.panel.moveInteraction(false)
                return event
            }
            WindowDragArea.DragView.cancelPendingClicks()
            if event.type == .keyDown {
                if event.window === self.commandPanel, self.model.commandThinking {
                    if event.keyCode == 53 { self.model.cancelDialogue(); return nil }
                    let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
                    if !event.modifierFlags.contains(.command) || ["v", "x", "z"].contains(key) { return nil }
                }
                if event.window === self.commandPanel, let editor = event.window?.firstResponder as? NSTextView,
                    editor.hasMarkedText() { return event }
                if self.handleAttachmentKey(event, from: .general) { return nil }
                if let window = event.window, window.isKeyWindow, CardDeleteKey.matches(event, in: window),
                   self.model.handleCardDelete(in: window, shell: self.panel) { return nil }
                if event.window === self.commandPanel && event.keyCode == 53 {
                    if self.model.inspectedDraftAttachment != nil {
                        self.model.inspectedDraftAttachment = nil
                        return nil
                    }
                    if self.model.voiceInput.active { self.model.voiceInput.cancel(); return nil }
                }
                if event.window === self.panel && event.keyCode == 53 {
                    if self.model.sourceIsFullscreen { self.model.activeWindowPlayer?.exit(); return nil }
                    if self.model.editingWebAddress { return event }
                }
                if let input = self.commandPanel, event.window === input,
                    event.keyCode == 36 || event.keyCode == 76,
                    event.modifierFlags.intersection([.command, .control, .option, .shift]) == .option,
                    let editor = input.firstResponder as? NSTextView, editor.isEditable, !editor.hasMarkedText()
                {
                    if !event.isARepeat && !self.model.voiceInput.active { self.model.sendCommand(forceNewTask: true) }
                    return nil
                }
                if event.window === self.commandPanel, event.keyCode == 53 {
                    self.model.discardCommandPanel()
                    return nil
                }
                if event.keyCode == 53, event.window === self.panel,
                    let resize = self.panel.firstResponder as? AttachedCardResizeArea.Area, resize.dragging
                {
                    resize.keyDown(with: event)
                    return nil
                }
                if event.keyCode == 53, event.window === self.panel,
                    let drag = self.panel.firstResponder as? WindowDragArea.DragView, drag.didDrag
                {
                    drag.keyDown(with: event)
                    return nil
                }
                if event.keyCode == 53, event.window === self.panel {
                    if self.model.taskShelfVisible {
                        self.model.taskShelfVisible = false
                    } else {
                        self.model.collapse()
                    }
                    return nil
                }
            } else {
                if self.activityStrip?.owns(event.window) == true || event.window === self.model.attachmentPicker && event.window != nil { return event }
                // A toolbar click decides whether to switch or dismiss on mouse-up.
                // Dismissing first here would make a second click reopen the same panel.
                let toolbarClick = event.type == .leftMouseDown && event.window === self.panel &&
                    self.model.capsuleToolbarContains(self.panel.convertPoint(toScreen: event.locationInWindow))
                if self.model.commandPanelVisible && event.window !== self.commandPanel && !self.model.commandThinking && !toolbarClick {
                    self.model.hideCommandPanel(restoreFocus: false)
                }
                if event.window !== self.panel && event.window !== self.commandPanel {
                    self.dismissDetails(at: NSEvent.mouseLocation)
                    self.model.predictionEngine.leaveTask()
                }
            }
            return event
        }
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        guard notification.object as? NSWindow === panel, programmaticResizeCount == 0,
              model.showingWeb, !model.taskShelfVisible else { return }
        if shellMotion.isRunning, let target = targetShellLayout {
            shellMotion.cancel()
            model.shellLayout = target.resized(to: panel.frame)
        }
        targetShellLayout = nil
        userResizeActive = true
        model.controlInteraction(true)
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        guard notification.object as? NSWindow === panel, userResizeActive else { return }
        synchronizeLiveResize()
        let content = model.shellLayout.content
        model.rememberWebSize(
            NSSize(
                width: content.width, height: content.height - (model.feedback == nil ? 0 : model.feedbackSize.height)))
        lastContentSize = model.shellContentSize
        userResizeActive = false
        model.controlInteraction(false)
        if displayRefreshPending { refreshCapsuleDisplay() }
        model.onResize?(model.windowSize)
    }
    func windowDidResize(_ notification: Notification) {
        guard notification.object as? NSWindow === panel, userResizeActive, programmaticResizeCount == 0 else { return }
        synchronizeLiveResize()
    }
    private func synchronizeLiveResize() {
        let layout = model.shellLayout.resized(to: panel.frame)
        model.shellLayout = layout
        targetShellLayout = layout
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        guard finishedLaunching, !model.isLiveTest else { return }
        refreshCapsuleDisplay()
        guard let display = model.pointerDisplay else { return }
        answerWindow.update()
        defer { activityStrip?.update() }
        let screens = NSScreen.screens
        if let window = commandPanel, model.commandPanelVisible {
            if screens.contains(where: { $0.frame.intersects(window.frame) }) {
                resizeCommandPanel()
            } else {
                placeCommandPanel(on: display)
            }
        }
    }

    private let termination: TerminationWait
    private var browserShutdown: Task<Void, Never>?
    private var systemIsWaiting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        systemIsWaiting = true
        return prepareToQuit(sender)
    }

    // A menu action may itself be executing on the main dispatch queue.
    // Let that action return before AppKit enters its termination loop so
    // async cleanup can resume on the main actor.
    @objc func quit() {
        guard !model.operationPrompts.isClosing else { return }
        if prepareToQuit(NSApp) == .terminateNow { NSApp.terminate(nil) }
    }

    private func prepareToQuit(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !model.operationPrompts.isClosing {
            model.operationPrompts.cancelAll()
            model.attachmentPicker?.cancel(nil)
            model.taskCode.shutDown()
            #if FERRILA_TRACELAB
            model.traceLab.stop(terminating: true, completion: termination.begin())
            #endif
            if model.systemBrowserHost.isRunning || NativeChromium.running {
                let done = termination.begin()
                browserShutdown = Task { [model] in
                    defer { done() }
                    await model.systemBrowserHost.shutdown()
                    guard !Task.isCancelled else { return }
                    await model.nativeBrowserHost.shutdown()
                    NativeChromium.shutdown()
                }
            }
        }
        return termination.decision { [weak self] in
            self?.browserShutdown?.cancel()
            if self?.systemIsWaiting == true { sender.reply(toApplicationShouldTerminate: true) }
            else { sender.terminate(nil) }
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        #if FERRILA_TRACELAB
        model.traceLab.stop(terminating: true)
        #endif
        model.taskRuntime.stopAll()
        model.stopReminderRepeats()
        model.voiceInput.cancel()
        model.stopReminderSound()
        if let outsideMonitor { NSEvent.removeMonitor(outsideMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        model.readinessTask?.cancel()
        model.connectionCheckTask?.cancel()
        model.saveSession(force: true)
        model.commitTaskChanges()
        model.handoffSource?.close()
        for browser in model.liveBrowsers { browser.dispose() }
        model.systemBrowserHost.stop()
        model.nativeBrowserHost.stop()
        shortcut.unregister()
    }
    func registerShortcut() {
        model.shortcutStatus =
            shortcut.register(model.settings.shortcut) ? "Ready" : "Shortcut is in use. Choose another combination."
    }
    @objc func showCardLibrary() { model.showCardLibrary() }
    @objc func askOrvlet() { model.selectChat(true) }
    @objc func openNativeAddress() { model.requestAddress() }
    private func makeCommandPanel() -> ShellPanel {
        let window = ShellPanel(
            contentRect: NSRect(x: 0, y: 0, width: CommandBarLayout.width, height: model.commandWindowHeight),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "Ask " + FerrilaEdition.name
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: CommandWindowView(model: model))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
        return window
    }
    func resizeCommandPanel(in bounds: NSRect? = nil) {
        guard let window = commandPanel, model.commandPanelVisible || !commandFade.isRunning else { return }
        guard let screen = bounds ?? window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        let height = min(model.commandWindowHeight, screen.height - 32)
        let width = min(CommandBarLayout.width, screen.width - 32)
        let start = window.frame
        let frame = NSRect(x: min(max(start.minX, screen.minX + 16), screen.maxX - width - 16),
                           y: min(max(start.maxY - height, screen.minY + 16), screen.maxY - height - 16),
                           width: width, height: height)
        guard targetCommandFrame != frame || (!commandResize.isRunning && start != frame) else { return }
        targetCommandFrame = frame
        let immediate = model.motionReduced || !window.isVisible || model.composerMarked || model.commandThinking
        commandResize.run(duration: immediate ? 0 : 0.15, window: window) { t in
            window.setFrame(CalmMotion.blend(start, frame, t), display: true)
        }
    }

    func placeCommandPanel(on display: PresentationDisplay, fresh: Bool = false) {
        guard let window = commandPanel else { return }
        if fresh || !display.owns(window.frame) {
            commandResize.cancel()
            targetCommandFrame = nil
            let size = NSSize(width: CommandBarLayout.width, height: model.commandWindowHeight)
            window.setFrame(display.commandFrame(size: size), display: true)
        }
        resizeCommandPanel(in: display.visible)
    }

    func prepareCommandPanelForDisplay(_ window: NSWindow) {
        // A pending dismissal must not order out the restored panel.
        commandFade.cancel()
        if window.ignoresMouseEvents || !window.isVisible { commandResize.cancel(); targetCommandFrame = nil }
    }

    static func canReturnCommandFocus(checking: Bool, frontmost: pid_t?, current: pid_t) -> Bool {
        !checking && frontmost == current
    }

    func showCommandPanel(_ visible: Bool, restoreFocus: Bool = true) {
        let checking = model.isLiveTest || CommandLine.arguments.contains("--background-checks")
        if visible {
            if restoreFocus && !checking && previousApplication == nil {
                previousApplication = NSWorkspace.shared.frontmostApplication
            }
            let fresh = commandPanel == nil
            if fresh { commandPanel = makeCommandPanel() }
            guard let window = commandPanel else { return }
            prepareCommandPanelForDisplay(window)
            model.commandPanelVisible = true
            model.chatVisible = true
            if (fresh || restoreFocus), let display = model.pointerDisplay {
                placeCommandPanel(on: display, fresh: fresh)
            } else {
                resizeCommandPanel()
            }
            if checking {
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.orderBack(nil)
                return
            }
            if !window.isVisible { window.alphaValue = 0 }
            window.ignoresMouseEvents = false
            window.revealCommand(takingFocus: restoreFocus)
            fade(window, to: 1, using: commandFade, duration: 0.12)
            if restoreFocus { model.commandFocusRequest += 1 }
        } else {
            #if FERRILA_TRACELAB
            model.traceLab.session?.closeCommand()
            #endif
            model.commandPanelVisible = false
            model.chatVisible = false
            if let window = commandPanel {
                window.ignoresMouseEvents = true
                if window.isKeyWindow { window.resignKey() }
                commandResize.cancel()
                targetCommandFrame = nil
                fade(window, to: 0, using: commandFade, duration: window.isVisible ? 0.12 : 0) {
                    window.orderOut(nil)
                }
            }
            // The user may have switched applications during an asynchronous
            // command. Never redirect their input to a stale foreground app.
            if restoreFocus, let previousApplication,
                Self.canReturnCommandFocus(checking:checking, frontmost:NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                           current:ProcessInfo.processInfo.processIdentifier),
                previousApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier
            {
                previousApplication.activate(options: [])
            }
            previousApplication = nil
        }
    }

    @objc func showPet() {
        showShell(true)
    }
    func showSetup(for previewModel: AppModel? = nil) {
        (previewModel ?? model).showPermissionsOnOpen = true
        openSettings(tab: 2, for: previewModel)
    }
    @objc func showSettings() { openSettings(tab: 0) }
    func openSettings(tab: Int, for previewModel: AppModel? = nil, setup: AppModel.LaunchSetup? = nil) {
        let owner = previewModel ?? model
        let ownerChanged = settingsOwner !== owner
        if ownerChanged { settingsOwner?.settingsWindow = nil }
        settingsOwner = owner
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 710),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = FerrilaEdition.name + " Settings"
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        owner.settingsWindow = settingsWindow
        if let window = settingsWindow {
            Self.installSettings(in: window, owner: owner, tab: tab, setup: setup, ownerChanged: ownerChanged)
        }
        NSApp.activate(ignoringOtherApps: true)
        if let window = settingsWindow {
            if !window.isVisible { window.alphaValue = 0 }
            window.makeKeyAndOrderFront(nil)
            fade(window, to: 1, using: settingsFade, duration: CalmMotion.content)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        window.contentView = nil
    }

    static func installSettings(in window: NSWindow, owner: AppModel, tab: Int,
                                setup: AppModel.LaunchSetup? = nil, ownerChanged: Bool = false) {
        if let setup {
            window.contentView = NSHostingView(rootView: DailyPermissionSetup(
                model: owner, requiresKey: setup == .apiKey
            ) { [weak window] in window?.close() })
        } else if !window.isVisible || ownerChanged || !(window.contentView is NSHostingView<SettingsView>) {
            window.contentView = NSHostingView(rootView: SettingsView(model: owner, initialTab: tab))
        } else {
            owner.settingsTabRequested = tab
        }
    }
}
