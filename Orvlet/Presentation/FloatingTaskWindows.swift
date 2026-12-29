import AppKit
import SwiftUI

// Floating and attached cards share the same first-press policy as their web content.
final class CardHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class FloatingTaskWindows: NSObject, NSWindowDelegate {
    private unowned let model: AppModel
    let titleBars = CardTitleBars()
    let documents = NSHashTable<CardDocumentHost.Page>.weakObjects()
    var movingDocuments: [UUID: CardDocumentHost.Page] = [:]
    private var positions: [UUID: CardAppSession.EditPosition] = [:]

    func rememberPosition(_ position: CardAppSession.EditPosition?, for id: UUID) {
        positions[id] = position
        guard let position else { return }
        Task { [weak self, weak position] in
            try? await Task.sleep(for:.seconds(3))
            if let position, self?.positions[id] === position { self?.positions[id] = nil }
        }
    }

    func takePosition(_ id: UUID) -> CardAppSession.EditPosition? {
        positions.removeValue(forKey:id)
    }

    // Preserve a live WebKit document while its SwiftUI host is folded away.
    // Only the bound document can resume, pause or retire its activity.
    private var folded: [UUID:CardDocumentHost.Page] = [:]

    func takeDocument(_ id: UUID) -> CardDocumentHost.Page? {
        movingDocuments.removeValue(forKey:id) ?? folded.removeValue(forKey:id)
    }

    func foldOrInvalidate(_ page: CardDocumentHost.Page) {
        guard case .program(_, let coordinator) = page.content,
              model.projectActivities[page.id] === coordinator.session.activity,
              coordinator.session.activity.phase != .idle, coordinator.session.issue == nil,
              model.work.view(page.id)?.selected == coordinator.selected,
              model.sideTasks.contains(where: { $0.id == page.id && !$0.hidden && $0.presentation.program == page.program })
        else { page.invalidate(); return }
        page.view.removeFromSuperview()
        folded[page.id] = page
    }

    func endActivity(_ id:UUID, session:CardAppSession) {
        guard let page = folded[id], case .program(_,let coordinator) = page.content,
              coordinator.session === session else { return }
        folded[id] = nil
        page.invalidate()
    }

    func discardActivity(_ id:UUID) {
        positions[id] = nil
        folded.removeValue(forKey:id)?.invalidate()
        movingDocuments.removeValue(forKey:id)?.invalidate()
        for page in documents.allObjects where page.id == id {
            if case .program(_,let coordinator) = page.content, coordinator.session.activity.phase != .idle {
                page.invalidate()
            }
        }
        model.projectActivities[id] = nil
    }

    func reconcileActivities(_ tasks:[SideTask]) {
        for (id, page) in folded {
            guard let task = tasks.first(where: { $0.id == id && !$0.hidden && $0.terminalLabel == nil }),
                  case .program(_,let coordinator) = page.content,
                  task.presentation.program == page.program,
                  model.work.view(id)?.selected == coordinator.selected,
                  model.work.view(id)?.closed != true else {
                folded[id] = nil
                page.invalidate()
                continue
            }
        }
    }

    func beginMove(_ id: UUID) {
        guard let page = documents.allObjects.first(where: { $0.id == id && $0.view.window != nil }) else { return }
        movingDocuments[id] = page
        Task { @MainActor [weak self, weak page] in
            try? await Task.sleep(for: .seconds(1))
            if let self, let page, self.movingDocuments[id] === page {
                self.movingDocuments[id] = nil
                if page.view.window == nil { self.foldOrInvalidate(page) }
            }
        }
    }

    private var panels: [UUID: FloatingPanel] = [:]
    private var returning: [UUID: FloatingPanel] = [:]
    private var lastInteractedID: UUID?
    private static let preferencesKey = "floatingTaskWindows.v1"
    private struct Placement: Codable {
        var frame: NSRect
        var pinned: Bool
        var automaticSize: Bool?
    }
    private var placements: [UUID: Placement]

    init(model: AppModel) {
        self.model = model
        placements = model.preferences.data(forKey: Self.preferencesKey)
            .flatMap { try? JSONDecoder().decode([UUID: Placement].self, from: $0) } ?? [:]
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func panel(for id: UUID) -> NSPanel? { panels[id] }
    func foldingSize(for id: UUID) -> NSSize? { panels[id]?.foldOrigin?.frame.size }

    func foldForTrash(_ id: UUID, completion: @escaping () -> Void) {
        guard let panel = panels[id] else { completion(); return }
        let origin = panel.frame
        let opacity = panel.alphaValue
        panel.pendingFit?.cancel()
        panel.pendingSave?.cancel()
        panel.initialLayout?.cancel()
        panel.initialLayout = nil
        panel.foldOrigin = (origin, panel.contentMinSize)
        panel.ignoresMouseEvents = true
        panel.contentMinSize = NSSize(width: 1, height: 1)
        let target = model.capsuleTarget(for: id)
        let animated = !model.motionReduced && !target.isEmpty
            && (!panel.isProbe || Self.probeBounds.contains(target))
        // The strip itself can be expanding. Follow its actual row until both settle.
        panel.motion.run(duration: animated ? CalmMotion.expand : 0, window: panel, update: { [weak self, weak panel] t in
            guard animated, let self, let panel else { return }
            let row = model.capsuleTarget(for: id)
            guard !row.isEmpty, !panel.isProbe || Self.probeBounds.contains(row) else { return }
            panel.setFrame(CalmMotion.blend(origin, row, t), display: true)
            panel.alphaValue = opacity * (1 - t * t * t * t)
        }, completion: { [weak panel] in
            // Leave the same WebKit document mounted until Undo or expiry.
            panel?.orderOut(nil)
            panel?.restoreFoldGeometry()
            completion()
        })
    }

    func restoreAfterTrash(_ id: UUID) {
        guard let panel = panels[id] else { return }
        panel.motion.cancel()
        panel.restoreFoldGeometry()
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
        if panel.isProbe { panel.orderBack(nil) } else { panel.orderFrontRegardless() }
    }

    var activeSourceID: UUID? {
        guard let id = lastInteractedID, panels[id]?.isVisible == true,
              model.sideTasks.first(where: { $0.id == id })?.opensSourceByDefault == true else { return nil }
        return id
    }

    func noteInteraction(_ id: UUID?) {
        lastInteractedID = id.flatMap { panels[$0] != nil ? $0 : nil }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let panel = notification.object as? FloatingPanel { noteInteraction(panel.taskID) }
    }

    @discardableResult
    func focus(_ id: UUID, expand: Bool = false) -> Bool {
        guard let panel = panels[id] else { return false }
        if let countdown = model.pendingCardTrash[id] {
            model.undoCardTrash(id, countdown: countdown)
            guard model.pendingCardTrash[id] == nil else { return false }
        }
        noteInteraction(id)
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        if !panel.isProbe {
            panel.orderFrontRegardless()
            if expand { panel.makeKey() }
        }
        return panel.isVisible
    }

    func defaultSize(for task: SideTask) -> NSSize {
        let proposed = model.cardWindowSize(task)
        if task.reading != nil {
            return proposed.height <= 230 ? NSSize(width: 450, height: proposed.height + 16) : NSSize(width: 510, height: 420)
        } else if task.kind == .timer {
            let history = model.timerDrafts[task.id]?.historyExpanded ?? false
            let height = TimerCard.contentHeight(model.timerEntries(in: task.id), historyExpanded: history)
            return NSSize(width: proposed.width, height: max(222, height + 34))
        } else if task.opensSourceByDefault { return NSSize(width: 710, height: 510) }
        else if task.kind == .workspace {
            // Start near the attached width. Give taller documents room to wrap less.
            let width = 352 + min(68, max(0, (proposed.height - 360) / 3)).rounded()
            return NSSize(width: width, height: min(720, max(180, proposed.height + 4)))
        } else { return NSSize(width: max(360, proposed.width), height: max(172, proposed.height + 8)) }
    }

    static func edgeFrame(size: NSSize, near anchor: NSRect, in bounds: NSRect, avoiding occupied: [NSRect]) -> NSRect? {
        let safe = bounds.insetBy(dx: 8, dy: 8)
        guard size.width <= safe.width, size.height <= safe.height else { return nil }
        let blocked = occupied.filter { !$0.isEmpty && $0.intersects(bounds) }.map { $0.integral.insetBy(dx: -12, dy: -12) }
        let corner = DockCorner(anchor: anchor, screen: bounds)
        let left = safe.minX, right = safe.maxX - size.width
        let bottom = safe.minY, top = safe.maxY - size.height
        let sides = corner.right ? [right, left] : [left, right]
        let ends = corner.top ? [top, bottom] : [bottom, top]
        func available(_ x: CGFloat, _ y: CGFloat) -> NSRect? {
            let frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
            return safe.contains(frame) && !blocked.contains(where: { $0.intersects(frame) }) ? frame : nil
        }
        let rows = blocked.map { corner.top ? $0.minY - size.height : $0.maxY }
            .sorted { corner.top ? $0 > $1 : $0 < $1 }
        for x in sides {
            for y in [ends[0]] + rows {
                if let frame = available(x, y) { return frame }
            }
        }
        let columns = blocked.map { corner.right ? $0.minX - size.width : $0.maxX }
            .sorted { corner.right ? $0 > $1 : $0 < $1 }
        for y in ends {
            for x in [sides[0]] + columns {
                if let frame = available(x, y) { return frame }
            }
        }
        return nil
    }

    private static let probeBounds = NSRect(x: -22000, y: -22000, width: 12000, height: 12000)

    private var cardFrames: [NSRect] {
        panels.values.map(\.frame) + returning.values.map(\.frame)
    }

    func wouldCoverCard(attaching task: SideTask) -> Bool {
        let anchor = model.shellLayout.compact
        let frames = cardFrames
        guard !frames.isEmpty else { return false }
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) }?.visibleFrame
            ?? Self.probeBounds
        let size = task.opensSourceByDefault ? model.preferredWebSize : model.attachedCardSize(task)
        let target = model.docked
            ? model.edgeStrip.place(at: model.edgeParking, content: size, in: screen)
            : ShellLayout.place(anchor: anchor, content: size, orientation: model.settings.compactLayout, screen: screen)
        return frames.contains { $0.insetBy(dx: -12, dy: -12).intersects(target.frame) }
    }

    @discardableResult
    func show(_ id: UUID, at point: NSPoint?, display: PresentationDisplay? = nil) -> Bool {
        if panels[id] != nil { return focus(id) }
        guard let task = model.sideTasks.first(where: { $0.id == id }) else { return false }
        returning.removeValue(forKey: id)?.retire()
        let rail = model.shellLayout.compact
        // Some background checks need normal persistence and turn isLiveTest off.
        // Only a synthetic display may override the isolated placement in those runs.
        let checking = model.isLiveTest || CommandLine.arguments.contains("--background-checks")
        let target = (point == nil ? display : nil).flatMap { screen in
            checking && NSScreen.screens.contains(where: { $0.frame.intersects(screen.frame) }) ? nil : screen
        }
        let offscreen = checking || (target == nil && !rail.isEmpty && !NSScreen.screens.contains { $0.frame.intersects(rail) })
        let placement = placements[id]
        let home = placement?.frame ?? rail
        let screen = NSScreen.screens.first { $0.frame.contains(point ?? NSPoint(x: home.midX, y: home.midY)) }
        let bounds = target?.visible ?? (offscreen ? Self.probeBounds
            : (screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768))
        let anchor = target.map { $0.owns(rail) ? rail : $0.defaultAnchor(rail.size) } ?? rail
        let minimum: NSSize
        if task.kind == .timer { minimum = NSSize(width: 328, height: 222) }
        else if model.usesMusicCard(task) { minimum = NSSize(width: 328, height: 224) }
        else if task.presentation.program != nil, !task.opensSourceByDefault {
            minimum = NSSize(width:300, height:134)
        }
        else { minimum = NSSize(width: 300, height: 180) }
        var size = defaultSize(for: task)
        // Older placements predate the manual-size flag. Preserve any custom frame.
        let oldHeight = max(220, model.cardWindowSize(task).height + 16)
        let oldDefault = task.kind == .workspace && placement?.frame.size == NSSize(width: 440, height: oldHeight)
        let auto = placement?.automaticSize ?? (placement == nil || oldDefault)
        if auto, task.kind == .workspace, !task.opensSourceByDefault {
            size.height = min(size.height, (bounds.height * 0.75).rounded())
        }
        var initial = placement?.frame ?? NSRect(origin: .zero, size: size)
        if oldDefault, placement?.automaticSize == nil {
            initial.origin.y = initial.maxY - size.height
            initial.size = size
        }
        var frame = Self.fit(initial, minimum: minimum, in: bounds)
        if let point {
            frame.origin = NSPoint(x: point.x - frame.width / 2, y: point.y - frame.height + 17)
        } else if placement == nil || target?.owns(home) == false || (target == nil && screen == nil && !offscreen) {
            let occupied = [model.shellLayout.frame, anchor] + model.reservedWindowFrames() + cardFrames
            let compact = task.opensSourceByDefault ? NSSize(width: 440, height: 320) : minimum
            guard let slot = Self.edgeFrame(size: frame.size, near: anchor, in: bounds, avoiding: occupied)
                ?? Self.edgeFrame(size: compact, near: anchor, in: bounds, avoiding: occupied) else { return false }
            frame = slot
        }
        let panel = FloatingPanel(contentRect: Self.fit(frame, minimum: minimum, in: bounds),
            styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.taskID = id
        panel.isProbe = offscreen
        panel.automaticSize = auto
        panel.probeDisplay = offscreen ? bounds : nil
        panel.title = task.kind == .timer ? task.timerSubject : task.title
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let pinned = placement?.pinned ?? true
        panel.level = pinned ? .floating : .normal
        panel.onReturn = { [weak model] in model?.foldLibraryCard(id) }
        let host = CardHostingView(rootView: FloatingTaskCard(model: model, id: id, pinned: pinned, minimumSize: minimum))
        host.sizingOptions = [.minSize]
        host.autoresizingMask = [.width, .height]
        host.frame = NSRect(origin: .zero, size: panel.frame.size)
        panel.contentView = host
        panel.contentMinSize = minimum
        panels[id] = panel
        panel.delegate = self
        // A saved document height is an estimate. Size from the first layout of
        // the actual view before revealing it. Never run a second copy to measure.
        let measureFirst = auto && task.kind == .workspace && !task.opensSourceByDefault
        if measureFirst || !model.motionReduced { panel.alphaValue = 0 }
        if measureFirst {
            panel.ignoresMouseEvents = true
            panel.initialLayout = Task { @MainActor [weak self, weak panel] in
                // Absolute-positioned or empty documents may have no intrinsic size.
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, let panel, panels[id] === panel else { return }
                reveal(panel)
            }
        }
        if offscreen { panel.orderBack(nil) } else { panel.orderFrontRegardless() }
        if !measureFirst { reveal(panel) }
        remember(panel)
        return true
    }

    func waitForInitialLayout(_ id: UUID) async {
        await panels[id]?.initialLayout?.value
    }

    private func reveal(_ panel: FloatingPanel) {
        panel.initialLayout?.cancel()
        panel.initialLayout = nil
        panel.ignoresMouseEvents = false
        let opacity = panel.alphaValue
        panel.motion.run(duration: model.motionReduced ? 0 : 0.14, window: panel) { [weak panel] t in
            panel?.alphaValue = opacity + (1 - opacity) * t
        }
    }

    // Fit the window, never write its measurements back into the saved project.
    func invalidateDocumentMeasurement(_ id: UUID) {
        guard let panel = panels[id] else { return }
        panel.pendingFit?.cancel()
        panel.pendingFit = nil
        panel.measurement = nil
    }

    func fitDocument(_ id: UUID, height: CGFloat, requiredWidth: CGFloat = 0) {
        guard let panel = panels[id], model.pendingCardTrash[id] == nil,
              height.isFinite, height > 0, requiredWidth.isFinite else { return }
        let finishingReflow = (panel.measurement?.width ?? 0) > 0 && requiredWidth == 0
        panel.measurement = NSSize(width: requiredWidth, height: ceil(height))
        panel.pendingFit?.cancel()
        guard panel.automaticSize, !panel.inLiveResize else { return }
        if panel.initialLayout != nil, let measurement = panel.measurement,
           let task = model.sideTasks.first(where: { $0.id == id }), !task.opensSourceByDefault {
            let width = panel.frame.width
            resizeDocument(panel, task: task, measurement: measurement)
            // When wrapping changes, the next measurement supplies the final height.
            if panel.frame.width == width { reveal(panel) }
            return
        }
        panel.pendingFit = Task { @MainActor [weak self, weak panel] in
            // Finish a width change in the next layout pass. Debounce independent
            // content changes so an expanding list only resizes its window once.
            if !finishingReflow {
                do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            guard let self, let panel, panels[id] === panel, panel.automaticSize, !panel.inLiveResize,
                  let task = model.sideTasks.first(where: { $0.id == id }), !task.opensSourceByDefault,
                  let measurement = panel.measurement else { return }
            resizeDocument(panel, task: task, measurement: measurement)
        }
    }

    private func resizeDocument(_ panel: FloatingPanel, task: SideTask, measurement: NSSize, reset: Bool = false) {
        let frame = panel.frame
        guard let bounds = panel.probeDisplay ?? panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        let proposed = model.cardWindowSize(task, surfaceHeight: measurement.height)
        let height = min(720, (bounds.height * 0.75).rounded(), proposed.height + 4)
        // Widen only on actual horizontal overflow. Wrapping at the new width
        // must not immediately undo the adjustment and retrigger layout.
        let width = max(reset ? defaultSize(for: task).width : frame.width, min(520, measurement.width))
        if panel.initialLayout == nil && !reset {
            resizeInPlace(panel, to: NSSize(width: width, height: height), in: bounds)
            return
        }
        let x = frame.midX > bounds.midX ? frame.maxX - width : frame.minX
        let y = frame.minY <= bounds.minY + 9 ? frame.minY : frame.maxY - height
        let target = NSRect(x: x, y: y, width: width, height: height)
        var next = Self.fit(target, minimum: panel.contentMinSize, in: bounds)
        guard abs(next.height - frame.height) > 2 || abs(next.width - frame.width) > 2 else { return }
        let occupied = panels.values.filter { $0 !== panel }.map(\.frame)
            + [model.shellLayout.frame] + model.reservedWindowFrames()
        let newlyCovered = occupied.filter { !$0.isEmpty && !$0.intersects(frame) && $0.intersects(next) }
        if !newlyCovered.isEmpty {
            // Try growing in the other direction before displacing the titlebar.
            let otherEdge = NSRect(x: next.minX, y: frame.minY, width: next.width, height: next.height)
            let alternate = Self.fit(otherEdge, minimum: panel.contentMinSize, in: bounds)
            if !occupied.contains(where: { !$0.isEmpty && $0.intersects(alternate) }) { next = alternate }
            else if let slot = Self.edgeFrame(size: next.size, near: frame, in: bounds, avoiding: occupied) { next = slot }
            else { return }
        }
        panel.setFrame(next, display: true)
        remember(panel)
    }

    // Grow downward first. If the bottom edge is blocked, keep the clicked
    // control under the pointer until it has left the card.
    private func resizeInPlace(_ panel: FloatingPanel, to size: NSSize, in bounds: NSRect) {
        let frame = panel.frame
        let safe = bounds.insetBy(dx: 8, dy: 8)
        let occupied = (panels.values.filter { $0 !== panel }.map(\.frame)
            + [model.shellLayout.frame] + model.reservedWindowFrames())
            .filter { !$0.isEmpty && !$0.intersects(frame) }
        var next = frame
        let right = min(frame.minX + size.width, safe.maxX)
        next.size.width = max(frame.width, right - frame.minX)
        for other in occupied where other.minX >= frame.maxX && other.intersects(next) {
            next.size.width = min(next.width, other.minX - frame.minX)
        }
        var bottom = min(frame.minY, safe.minY)
        for other in occupied where other.maxY <= frame.minY
            && other.maxX > next.minX && other.minX < next.maxX {
            bottom = max(bottom, other.maxY)
        }
        let target = max(size.height, panel.contentMinSize.height)
        next.size.height = min(frame.maxY - bottom, target)
        next.origin.y = frame.maxY - next.height
        panel.deferredFit = false
        if next.height + 2 < target {
            if titleBars.pointerOver(panel) {
                panel.deferredFit = true
            } else {
                let taller = NSRect(x: next.minX, y: next.minY, width: next.width, height: target)
                if taller.maxY <= safe.maxY && !occupied.contains(where: { $0.intersects(taller) }) {
                    next = taller
                }
            }
        }
        guard abs(next.height - frame.height) > 2 || abs(next.width - frame.width) > 2 else { return }
        panel.setFrame(next, display: true)
        remember(panel)
    }

    func finishDeferredFit(of window: NSWindow) {
        guard let panel = window as? FloatingPanel, panels[panel.taskID] === panel, panel.deferredFit,
              panel.foldOrigin == nil, panel.isVisible, !panel.inLiveResize else { return }
        panel.deferredFit = false
        fitWorkflowOutput(panel.taskID)
    }

    func fitWorkflowOutput(_ id: UUID) {
        guard let panel = panels[id], model.pendingCardTrash[id] == nil, panel.automaticSize, !panel.inLiveResize,
              let task = model.sideTasks.first(where: { $0.id == id }) else { return }
        if let measurement = panel.measurement {
            resizeDocument(panel, task: task, measurement: measurement)
            return
        }
        let frame = panel.frame
        let height = defaultSize(for:task).height
        guard frame.height < height else { return }
        guard let bounds = panel.probeDisplay ?? panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        resizeInPlace(panel, to: NSSize(width: frame.width, height: height), in: bounds)
    }

    func restoreDefaultSize(of window: NSWindow) {
        guard let panel = window as? FloatingPanel else { return }
        restoreDefaultSize(panel.taskID)
    }

    func restoreDefaultSize(_ id: UUID) {
        guard let panel = panels[id], let task = model.sideTasks.first(where: { $0.id == id }) else { return }
        panel.automaticSize = true
        panel.pendingFit?.cancel()
        if let measurement = panel.measurement, !task.opensSourceByDefault {
            resizeDocument(panel, task: task, measurement: measurement, reset: true)
            remember(panel)
            return
        }
        let frame = panel.frame
        let size = defaultSize(for: task)
        let target = NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height, width: size.width, height: size.height)
        let bounds = panel.isProbe ? Self.probeBounds
            : (panel.screen ?? NSScreen.main)?.visibleFrame ?? target.insetBy(dx: -8, dy: -8)
        panel.setFrame(Self.fit(target, minimum: panel.minSize, in: bounds), display: true)
        remember(panel)
    }

    func setPinned(_ pinned: Bool, for id: UUID) {
        guard let panel = panels[id] else { return }
        panel.level = pinned ? .floating : .normal
        remember(panel)
    }

    func dismiss(_ id: UUID, returning toCapsule: Bool) {
        if model.pendingCardTrash[id]?.presentation == .floating { model.pendingCardTrash[id] = nil }
        returning.removeValue(forKey: id)?.retire()
        if id == lastInteractedID { lastInteractedID = nil }
        if !toCapsule, placements.removeValue(forKey: id) != nil { save() }
        guard let panel = panels.removeValue(forKey: id) else { return }
        panel.restoreFoldGeometry()
        if toCapsule { remember(panel) }
        panel.delegate = nil
        panel.motion.cancel()
        guard toCapsule, panel.initialLayout == nil, !panel.isProbe, !model.motionReduced,
              let task = model.sideTasks.first(where: { $0.id == id }) else {
            panel.retire()
            return
        }
        let origin = panel.frame
        panel.ignoresMouseEvents = true
        panel.minSize = NSSize(width: 1, height: 1)
        let host = NSHostingView(rootView: FloatingReturnLabel(task: task, accent: model.accent)
            .preferredColorScheme(model.settings.appearance.scheme))
        host.sizingOptions = []
        panel.contentView = host
        returning[id] = panel
        let opacity = panel.alphaValue
        let target = model.capsuleTarget(for: id)
        let sameScreen = !target.isEmpty && panel.screen?.frame.intersects(target) == true
        panel.motion.run(duration: sameScreen ? CalmMotion.collapse : 0.14, window: panel, update: { [weak panel] t in
            if sameScreen { panel?.setFrame(CalmMotion.blend(origin, target, t), display: true) }
            panel?.alphaValue = opacity * (1 - t * t)
        }, completion: { [weak self, weak panel] in
            panel?.retire()
            self?.returning[id] = nil
        })
    }

    func reset() {
        placements.removeAll()
        model.preferences.removeObject(forKey: Self.preferencesKey)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        if let panel = notification.object as? FloatingPanel {
            panel.pendingFit?.cancel()
            panel.automaticSize = false
            remember(panel)
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard let panel = notification.object as? FloatingPanel, panel.foldOrigin == nil, !panel.inLiveResize else { return }
        panel.pendingSave?.cancel()
        panel.pendingSave = Task { @MainActor [weak self, weak panel] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let panel, panel.delegate === self else { return }
            self?.remember(panel)
        }
    }

    private func remember(_ panel: FloatingPanel) {
        let active = Set(model.sideTasks.map(\.id))
        placements = placements.filter { active.contains($0.key) }
        placements[panel.taskID] = Placement(frame: panel.frame, pinned: panel.level == .floating,
                                            automaticSize: panel.automaticSize)
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(placements) { model.preferences.set(data, forKey: Self.preferencesKey) }
    }

    @objc private func screensChanged() {
        for panel in panels.values where !panel.isProbe {
            guard let screen = panel.screen ?? NSScreen.main else { continue }
            panel.setFrame(Self.fit(panel.frame, minimum: panel.minSize, in: screen.visibleFrame), display: true)
        }
    }

    private static func fit(_ frame: NSRect, minimum: NSSize, in bounds: NSRect) -> NSRect {
        let safe = bounds.insetBy(dx: 8, dy: 8)
        let width = min(safe.width, max(minimum.width, frame.width))
        let height = min(safe.height, max(minimum.height, frame.height))
        return NSRect(x: min(max(safe.minX, frame.minX), safe.maxX - width),
            y: min(max(safe.minY, frame.minY), safe.maxY - height), width: width, height: height)
    }
}

private final class FloatingPanel: NSPanel {
    var taskID = UUID()
    var foldOrigin: (frame: NSRect, minimum: NSSize)?
    var isProbe = false
    var probeDisplay: NSRect?
    var automaticSize = true
    var deferredFit = false
    var measurement: NSSize?
    var initialLayout: Task<Void, Never>?
    var pendingFit: Task<Void, Never>?
    let motion = CalmMotionDriver()
    var pendingSave: Task<Void, Never>?
    var onReturn: (() -> Void)?
    override var canBecomeKey: Bool { !isProbe }
    override var canBecomeMain: Bool { false }
    override func performClose(_ sender: Any?) { onReturn?() }
    func restoreFoldGeometry() {
        guard let origin = foldOrigin else { return }
        setFrame(origin.frame, display: false)
        contentMinSize = origin.minimum
        foldOrigin = nil
    }
    func retire() {
        initialLayout?.cancel()
        pendingFit?.cancel()
        pendingSave?.cancel()
        motion.cancel()
        onReturn = nil
        orderOut(nil)
        contentView = nil
        close()
    }
}

private struct FloatingReturnLabel: View {
    let task: SideTask
    let accent: Color
    var body: some View {
        HStack(spacing: 6) {
            CalmGlyph(symbol: task.symbol, accent: accent)
            Text(task.title).font(.system(size: 11, weight: .medium, design: .rounded)).lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }
}
