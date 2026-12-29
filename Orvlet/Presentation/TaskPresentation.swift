import AppKit
import SwiftUI

struct ProjectSurface: NSViewRepresentable {
    @MainActor final class Mount {
        let id: UUID
        weak var view: NSView?
        let ready: () -> Bool
        init(_ view: NSView, id:UUID, ready: @escaping () -> Bool) {
            self.id = id
            self.view = view
            self.ready = ready
        }
    }
    final class Marker: NSView {
        var taskID: UUID?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    let model: AppModel
    let id: UUID
    var capsule = false

    func makeNSView(context: Context) -> Marker {
        let view = Marker()
        (capsule ? model.presentedCapsules : model.presentedProjects).add(view)
        return view
    }
    func updateNSView(_ view: Marker, context: Context) { view.taskID = id }
}

enum TaskLocation: String, Codable { case capsule, attached, window }

extension SideTask {
    var presentationPurpose: String {
        if let scratchpad { return scratchpad.card.rawValue }
        if let reading {
            let long = reading.prompt.count > 320 || reading.requiresPage || reading.answer.count > 500
            return reading.intent.rawValue + (long ? ".long" : ".short")
        }
        if isMediaTask { return "playback" }
        if taskSurface?.fields.isEmpty == false { return "form" }
        if taskSurface?.runtime != nil { return "monitor" }
        return kind.rawValue
    }
}

@MainActor
final class PresentationMemory {
    private struct Vote: Codable {
        let id: UUID
        var choice: String
    }
    private let key = "presentation.choices.v1"
    private unowned let model: AppModel
    private var history: [String: [Vote]]
    private struct Activity {
        var last = Date.distantPast
        var counts = [TaskLocation: Int]()
    }
    private var activity: [UUID: Activity] = [:]
    init(model: AppModel) {
        self.model = model
        history = model.preferences.data(forKey: key).flatMap { try? JSONDecoder().decode([String: [Vote]].self, from: $0) } ?? [:]
    }
    func reset() {
        for key in model.preferences.dictionaryRepresentation().keys where key.hasPrefix("reading.copy.") || key.hasPrefix("reading.font.") {
            model.preferences.removeObject(forKey: key)
        }
        history.removeAll()
        activity.removeAll()
        model.preferences.removeObject(forKey: key)
        model.floatingWindows.reset()
    }
    private func preferred(_ category: String) -> String? {
        guard model.predictionEngine.enabled, let votes = history[category], votes.count >= 2 else { return nil }
        let recent = votes.suffix(5)
        let counts = Dictionary(grouping: recent, by: \.choice)
        return counts.first { $0.value.count * 2 > recent.count }?.key
    }
    private func record(_ task: SideTask, category: String, choice: String) {
        guard model.predictionEngine.enabled else { return }
        var votes = history[category] ?? []
        if votes.last(where: { $0.id == task.id })?.choice == choice { return }
        votes.removeAll { $0.id == task.id }
        votes.append(Vote(id: task.id, choice: choice))
        history[category] = Array(votes.suffix(5))
        model.preferences.set(try? JSONEncoder().encode(history), forKey: key)
    }
    func used(_ task: SideTask, in location: TaskLocation, explicit: Bool = false) {
        guard model.predictionEngine.enabled else { return }
        let now = Date()
        var usage = activity[task.id] ?? Activity()
        guard explicit || now.timeIntervalSince(usage.last) > 1 else { return }
        usage.last = now
        usage.counts[location, default: 0] += explicit ? 2 : 1
        if activity.count > 64 { activity = activity.filter { now.timeIntervalSince($0.value.last) < 3600 } }
        activity[task.id] = usage
        if usage.counts[location] == usage.counts.values.max() {
            record(task, category: task.presentationPurpose, choice: location.rawValue)
        }
    }
    func choseSource(_ task: SideTask, _ source: Bool) {
        record(task, category: "source." + task.presentationPurpose, choice: source ? "page" : "card")
    }
    func source(for task: SideTask) -> Bool? {
        preferred("source." + task.presentationPurpose).map { $0 == "page" }
    }
    func firstLocation(for task: SideTask, request: String, nextUse: CardPlacement.NextUse? = nil) -> TaskLocation {
        if let requested = model.requestedLocations[task.id] ?? RequestRun.current?.requestedLocation { return requested }
        if let choice = preferred(task.presentationPurpose).flatMap(TaskLocation.init(rawValue:)) { return choice }
        return .window
    }
}

extension AppModel {
    var deleteTaskLabel: String { settings.commandBarLanguage.usesChinese() ? "移入回收站" : "Move to Trash" }

    func capsuleTarget(for id: UUID, in frame: NSRect? = nil) -> NSRect {
        let anchor = frame ?? capsuleFrame
        let grouped = pendingCardTrash[id] == nil && sideTasks.first(where: { $0.id == id })?.kind == .timer
        let key = grouped ? timerTool?.id : id
        if docked, let key {
            let layout = edgeStrip
            if let row = layout.rows[key] { return layout.screenRect(row, in: frame ?? shellLayout.compact) }
        }
        if let rect = compactSourceFrames[key] {
            return NSRect(x: anchor.minX + rect.minX, y: anchor.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
        guard let idx = ambientTasks.firstIndex(where: { $0.id == key }) else { return anchor }
        return anchor.stripRect(floatingStrip.row(idx))
    }

    func capsuleOwner(_ id: UUID) -> UUID {
        guard sideTasks.first(where: { $0.id == id })?.kind == .timer, timerTool?.id == id else { return id }
        return primaryTimerEntry?.id ?? id
    }

    func presentNewTask(_ id: UUID, request: String, nextUse: CardPlacement.NextUse? = nil) {
        defer { requestedLocations[id] = nil }
        guard var task = listedTasks.first(where: { $0.id == id }), !task.hidden,
              !detachedIDs.contains(id), task.terminalLabel == nil else { return }
        if task.kind == .web, let preferred = presentationMemory.source(for: task),
           let i = sideTasks.firstIndex(where: { $0.id == id }), task.isMediaTask || task.markup != nil || task.plan?.markup != nil {
            task.prefersSource = preferred
            sideTasks[i].prefersSource = preferred
        }
        let display = pointerDisplay
        switch presentationMemory.firstLocation(for: task, request: request, nextUse: nextUse) {
        case .capsule:
            onShow?()
            onResize?(windowSize)
        case .attached:
            if commandPanelVisible || (!collapsed && pinned && selectedTaskID != id) || floatingWindows.wouldCoverCard(attaching: task) {
                openIndependent(id, at: nil, display: display)
            } else {
                selectTask(id, expanded: true)
            }
        case .window: openIndependent(id, at: nil, display: display)
        }
    }

    func displayedProject(_ id: UUID, capsule:Bool = false) -> NSWindow? {
        guard let task = listedTasks.first(where: { $0.id == id && !$0.hidden && $0.terminalLabel == nil }) else { return nil }
        let detached = detachedIDs.contains(id)
        if capsule {
            guard windowOwner(for:id) == nil, collapsed || selectedTaskID != id, draggingTaskID != id else { return nil }
        } else if !detached {
            guard selectedTaskID == id, selectedSideTask?.id == id, !collapsed, !taskShelfVisible,
                  !shellLayout.localVisibleContent.isEmpty, (shellLayout.reveal?.fraction ?? 1) >= 0.99 else { return nil }
        }
        let markers = capsule ? presentedCapsules : presentedProjects
        let markerID = capsule && task.kind == .timer ? timerTool?.id : id
        for marker in markers.allObjects where marker.taskID == markerID {
            guard let window = marker.window, window.isVisible, !window.isMiniaturized, !window.ignoresMouseEvents,
                  window.alphaValue > 0, !marker.isHiddenOrHasHiddenAncestor, !marker.visibleRect.isEmpty,
                  detached ? window === floatingWindows.panel(for:id) : window is ShellPanel else { continue }
            if !capsule && task.taskSurface != nil {
                guard projectMounts.allObjects.contains(where:{ mount in
                    guard mount.id == id, let view = mount.view, view.window === window, !view.isHiddenOrHasHiddenAncestor,
                          !view.visibleRect.isEmpty else { return false }
                    return mount.ready()
                }) else { continue }
            }
            if !isLiveTest {
                let rect = window.convertToScreen(marker.convert(marker.visibleRect, to:nil))
                guard window.occlusionState.contains(.visible), window.isOnActiveSpace,
                      NSScreen.screens.contains(where:{ $0.visibleFrame.intersects(rect) }) else { continue }
            }
            return window
        }
        return nil
    }

    func revealProject(_ id: UUID, restored: Bool = false) async throws {
        let expected = work.view(id)?.selected
        var confirmed = false
        defer {
            Diagnostics.record("project_reveal", ["taskID":id.uuidString, "verified":confirmed,
                                                  "detached":detachedIDs.contains(id)])
        }
        let reopening = work.view(id)?.closed == true || work.view(id)?.hidden == true
        if reopening || !sideTasks.contains(where:{ $0.id == id }) {
            guard restoreHistoryTask(id,showCard:false) else { throw PipelineFailure.targetUnavailable }
        }
        guard let task = listedTasks.first(where:{ $0.id == id && $0.terminalLabel == nil }) else {
            throw PipelineFailure.targetUnavailable
        }
        if detachedIDs.contains(id) && floatingWindows.panel(for:id) == nil { removePresentation(id) }
        if !detachedIDs.contains(id), (reopening || restored),
           presentationMemory.firstLocation(for:task,request:"") == .window {
            openIndependent(id,at:nil,display:pointerDisplay)
        }
        guard selectTask(id,expanded:true) else { throw PipelineFailure.presentation }
        let location:TaskLocation = detachedIDs.contains(id) ? .window : .attached
        confirmed = try await waitForProject(id,version:expected,at:location,until:Self.projectDisplayDeadline(renderer:.shared),requireCommandDismissal:true)
        guard confirmed else { throw PipelineFailure.presentation }
    }

    // Share one wall-clock limit across the whole presentation, even for a group
    // of windows. A cold WebKit process can still be preparing its first page.
    static func projectDisplayDeadline(renderer:WebRenderer) -> ContinuousClock.Instant {
        .now + .seconds(renderer.ready ? 4 : 10)
    }

    func waitForProject(_ id:UUID, version:UUID?, at location:TaskLocation, until deadline:ContinuousClock.Instant, requireCommandDismissal:Bool = false) async throws -> Bool {
        let capsule = location == .capsule
        var limit = deadline
        repeat {
            try Task.checkCancellation()
            guard work.view(id)?.selected == version, let task = libraryQuickTask(id) else { return false }
            // Only a web-backed surface waits for the renderer. Once it is
            // available, allow the usual four seconds for layout and readback.
            if capsule || task.taskSurface == nil || WebRenderer.shared.ready {
                limit = min(limit, .now + .seconds(4))
            }
            if (!requireCommandDismissal || !commandPanelVisible), (location == .window) == (windowOwner(for:id) != nil),
               displayedProject(id,capsule:capsule) != nil { return true }
            try await Task.sleep(for:.milliseconds(25))
        } while ContinuousClock.now < limit
        return false
    }

    func detachTask(_ capsule: UUID, at point: NSPoint) {
        guard let task = listedTasks.first(where: { $0.id == capsule }) else { return }
        libraryUsed(capsule)
        presentationMemory.used(task, in: .window, explicit: true)
        openIndependent(capsule, at: point)
    }

    func openIndependent(_ id: UUID, at point: NSPoint?, display: PresentationDisplay? = nil, groupTimers: Bool = true) {
        if let owner = windowOwner(for: id) { floatingWindows.focus(owner); return }
        floatingWindows.beginMove(id)
        let movingTool = groupTimers && point != nil && timerTool?.id == id
        let current = selectedSideTask
        if !collapsed && !taskShelfVisible && (current?.id == id || (movingTool && current?.kind == .timer)) {
            if point != nil, current?.kind == .web, let i = sideTasks.firstIndex(where: { $0.id == id }) {
                sideTasks[i].prefersSource = webExpanded
            }
            collapse()
        }
        if movingTool {
            for task in listedTasks where task.kind == .timer && task.id != id && windowOwner(for: task.id) == nil {
                timerWindowOwners[task.id] = id
            }
        }
        detachedIDs.insert(id)
        if !floatingWindows.show(id, at: point, display: display) {
            detachedIDs.remove(id)
            onShow?()
        }
        rememberWindows()
        reconcileTasks()
    }

    func returnToCapsule(_ id: UUID) {
        guard detachedIDs.contains(id) else { return }
        floatingWindows.beginMove(id)
        detachedIDs.remove(id)
        rememberWindows()
        if let index = sideTasks.firstIndex(where: { $0.id == id }), sideTasks[index].hidden { showTask(id) }
        reconcileTasks()
        onShow?()
        floatingWindows.dismiss(id, returning: true)
    }

    func rememberWindows() {
        timerWindowOwners = timerWindowOwners.filter { detachedIDs.contains($0.value) }
        preferences.set(detachedIDs.map(\.uuidString), forKey: "presentation.windows.v1")
        preferences.set(try? JSONEncoder().encode(timerWindowOwners), forKey: "presentation.timerRows.v1")
    }

    func restoreTaskWindows() {
        let saved = Set((preferences.stringArray(forKey: "presentation.windows.v1") ?? []).compactMap(UUID.init(uuidString:)))
        let timers = Set(listedTasks.filter { $0.kind == .timer }.map(\.id))
        if let data = preferences.data(forKey: "presentation.timerRows.v1"),
           let rows = try? JSONDecoder().decode([UUID: UUID].self, from: data) {
            timerWindowOwners = rows.filter {
                timers.contains($0.key) && !saved.contains($0.key) && timers.contains($0.value) && saved.contains($0.value)
            }
        }
        for task in listedTasks where saved.contains(task.id) {
            detachedIDs.insert(task.id)
            if !floatingWindows.show(task.id, at: nil) { detachedIDs.remove(task.id) }
        }
        if !saved.isEmpty { rememberWindows(); reconcileTasks() }
    }

    func removePresentation(_ id: UUID) {
        if projectActivities[id] != nil { floatingWindows.discardActivity(id) }
        readingRequests.cancel(id)
        timerDrafts[id] = nil
        floatingWindows.dismiss(id, returning: false)
        if detachedIDs.remove(id) != nil || timerWindowOwners.removeValue(forKey: id) != nil { rememberWindows() }
    }

    func deletePresentedTask(_ id: UUID) {
        guard !InstalledProject.ids.contains(id) else { return }
        Task { @MainActor [weak self] in await self?.deleteHistoryTasks([id]) }
    }

    func setContentPreference(_ id: UUID, source: Bool, learn: Bool = true) {
        guard let index = sideTasks.firstIndex(where: { $0.id == id && $0.kind == .web }) else { return }
        sideTasks[index].prefersSource = source
        if learn {
            presentationMemory.choseSource(sideTasks[index], source)
            if source { floatingWindows.noteInteraction(id); predictionEngine.sourceInteracted() }
        }
        commitNativeChanges()
    }

    func recordPanelInteraction(_ id: UUID) {
        guard let task = sideTasks.first(where: { $0.id == id }) else { return }
        recordTaskEvent(id, "interacted")
        floatingWindows.noteInteraction(id)
        predictionEngine.cardInteracted(id)
        presentationMemory.used(task, in: detachedIDs.contains(id) ? .window : .attached)
    }
}
