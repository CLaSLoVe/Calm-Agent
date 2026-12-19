import SwiftUI

enum EdgeMove {
    case drag(start: NSPoint, point: NSPoint)
    case drop(at: NSPoint)
    case cancel
}

/// Latch the first unambiguous direction. Drifting off a row during a sort
/// must never turn it into a detach, close or deletion.
struct EdgeCardDrag {
    enum Direction { case along, across }
    let edge: CapsuleEdge
    var direction: Direction?

    mutating func track(_ delta: NSPoint) {
        guard direction == nil, hypot(delta.x, delta.y) >= 5 else { return }
        let along = abs(edge.vertical ? delta.y : delta.x)
        let across = abs(edge.inward(delta))
        if along > across * 1.2 { direction = .along }
        if across > along * 1.2 { direction = .across }
    }

    func opens(_ delta: NSPoint) -> Bool {
        direction == .across && edge.inward(delta) >= 28
    }
}

extension AppModel {
    var docked: Bool { settings.capsuleMode == .edge }

    func edgeShowsFull(_ task: SideTask) -> Bool {
        if pendingCardTrash[task.id] != nil || task.terminalLabel != nil { return true }
        return edgeCardChoices[task.id.uuidString] ??
            (task.isMediaTask || task.kind == .timer || task.capsuleAction != nil || projectActivities[task.id] != nil)
    }

    // Moving from the toolbar into the list ends the hover, but the same
    // button must stay in place until the list closes.
    var edgeStripExpanded: Bool { edgeRevealed || taskShelfVisible }

    var edgeStrip: EdgeStripLayout {
        let edge = edgeParking.edge
        return EdgeStripLayout(edge: edge, expanded: edgeStripExpanded, items: ambientTasks.map {
            ($0.id, edgeShowsFull($0), edge.vertical ? 0 : $0.capsuleAction?.buttonWidth ?? 0)
        })
    }

    func toggleEdgeCard(_ id: UUID) {
        guard docked, let task = ambientTasks.first(where: { $0.id == id }),
              pendingCardTrash[id] == nil, task.terminalLabel == nil else { return }
        edgeCardChoices[id.uuidString] = !edgeShowsFull(task)
        preferences.set(edgeCardChoices, forKey: "capsule.edgeCards")
        // The preference applies when the pointer leaves. Keep all targets in
        // place during this visit, including the arrows on neighbouring rows.
        if !edgeRevealed { onResize?(windowSize) }
    }

    func setCapsuleEdge(_ edge: CapsuleEdge) {
        guard docked, edge != edgeParking.edge else { return }
        edgeHover.reset()
        edgeParking = EdgeParking(edge: edge, displayID: edgeParking.displayID)
        edgeParking.save(preferences)
        onResize?(windowSize)
        onShow?()
    }
}

/// Track a visit independently of dimming, keyboard focus and changes to the panel's frame.
@MainActor
final class EdgeStripHover {
    private weak var model: AppModel?
    private var pending: Task<Void, Never>?
    private var over = false
    private var last: NSPoint?
    var moving = false

    init(model: AppModel) { self.model = model }

    func reset() {
        pending?.cancel()
        pending = nil
        over = false
        last = nil
        guard let model else { return }
        if model.edgeHoveredID != nil { model.edgeHoveredID = nil }
        if model.edgeRevealed { model.edgeRevealed = false }
    }

    func exited(at point: NSPoint?, in layout: EdgeStripLayout) {
        // Changing edges can produce an exit from the old tracking area after the drop.
        if let model, model.edgeRevealed, model.edgeStrip.hit(point, in: model.shellLayout.compact).inside { return }
        pointer(nil, in: layout)
    }

    func pointer(_ point: NSPoint?, in layout: EdgeStripLayout, afterDrag: Bool = false) {
        // Re-hit the current layout even if the screen point did not change while snapping.
        guard let model, model.docked, !moving, afterDrag || last != point else { return }
        last = point
        let hit = layout.hit(point, in: model.shellLayout.compact)
        let id = hit.id
        // A folded bottom row grows into the grip's space. Keep the grip under
        // the pointer for dragging and inspecting progress until a row is entered.
        let inside = hit.inside && (layout.expanded || layout.rows.isEmpty || id != nil || layout.edge.vertical)
        if model.edgeRevealed, id != model.edgeHoveredID { model.edgeHoveredID = id }
        guard afterDrag || inside != over else { return }
        over = inside
        pending?.cancel()
        guard inside != model.edgeRevealed else { return }
        // Snapping to a screen edge can put the grip just outside the pointer.
        let delay = inside ? 120 : (afterDrag ? 600 : 250)
        pending = Task { [weak self, weak model] in
            do {
                try await Task.sleep(for: .milliseconds(delay))
                guard let self, let model else { return }
                while model.menuTracking || model.activeInteractions > 0 || model.draggingTaskID != nil ||
                        (!model.isLiveTest && NSEvent.pressedMouseButtons != 0) {
                    try await Task.sleep(for: .milliseconds(60))
                }
                try Task.checkCancellation()
                guard model.docked, !moving, over == inside else { return }
                model.edgeRevealed = inside
                model.edgeHoveredID = inside ? model.edgeStrip.hit(last, in: model.shellLayout.compact).id : nil
                model.onResize?(model.windowSize)
            } catch {}
        }
    }
}

/// AppKit tracks mouse entry even when another application is active.
struct EdgeStripTracking: NSViewRepresentable {
    let hover: EdgeStripHover
    let layout: EdgeStripLayout

    func makeNSView(context: Context) -> Area {
        let view = Area()
        view.hover = hover
        view.layout = layout
        view.addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: view, userInfo: nil))
        return view
    }
    func updateNSView(_ view: Area, context: Context) {
        view.hover = hover
        view.layout = layout
    }

    final class Area: NSView {
        weak var hover: EdgeStripHover?
        var layout: EdgeStripLayout?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseMoved(with event: NSEvent) {
            if let layout { hover?.pointer(window?.convertPoint(toScreen: event.locationInWindow), in: layout) }
        }
        override func mouseExited(with event: NSEvent) {
            if let layout { hover?.exited(at: window?.convertPoint(toScreen: event.locationInWindow), in: layout) }
        }
    }
}
