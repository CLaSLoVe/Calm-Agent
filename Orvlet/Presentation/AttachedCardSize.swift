import SwiftUI

/// A size preference belongs to this card in the strip. Standalone windows
/// and the original browser page already own separate placement preferences.
enum AttachedCardSize {
    static let key = "capsule.attachedSizes"
    static let stage = NSSize(width: 360, height: 225)
    static let title: CGFloat = 30
    static let minimum = NSSize(width: 284, height: 130)

    static func load(_ defaults: UserDefaults) -> [UUID: NSSize] {
        guard let data = defaults.data(forKey: key),
              let sizes = try? JSONDecoder().decode([UUID: NSSize].self, from: data) else { return [:] }
        return sizes.filter { _, size in
            size.width.isFinite && size.height.isFinite && size.width >= minimum.width && size.height >= minimum.height
        }
    }
    static func save(_ sizes: [UUID: NSSize], in defaults: UserDefaults) {
        if sizes.isEmpty { defaults.removeObject(forKey: key) }
        else if let data = try? JSONEncoder().encode(sizes) { defaults.set(data, forKey: key) }
    }
}

extension AppModel {
    func hasManualCardSize(_ id: UUID) -> Bool {
        resizingCard?.id == id || attachedCardSizes[id] != nil
    }

    func attachedCardSize(_ card: SideTask?) -> NSSize {
        guard let card else { return cardWindowSize(nil) }
        if let drag = resizingCard, drag.id == card.id { return drag.size }
        if let saved = attachedCardSizes[card.id] { return saved }
        let markup = card.presentation
        guard markup.program != nil || markup.scene != nil else { return cardWindowSize(card) }
        // Legacy views may have saved the 100 pt document floor for a surface
        // that actually takes all available space. Start it at 16:10 and let
        // documents with an intrinsic height report their actual dimensions.
        let height = measuredProjects[card.id] ?? max(AttachedCardSize.stage.height, markup.height)
        var size = cardWindowSize(card, surfaceHeight: height)
        size.width = AttachedCardSize.stage.width
        return size
    }

    func measureAttachedProject(_ id: UUID, height: CGFloat, viewport: Bool) {
        guard height.isFinite, height > 0, selectedTaskID == id, !collapsed, !hasManualCardSize(id) else { return }
        let fitting = viewport ? max(AttachedCardSize.stage.height, height) : height
        pendingAttachedFit?.cancel()
        pendingAttachedFit = nil
        // Accept the first measurement immediately. A live update may
        // produce several intermediate layouts before the DOM settles.
        if let current = measuredProjects[id] {
            guard abs(current - fitting) > 2 else { return }
            pendingAttachedFit = Task { @MainActor [weak self] in
                do { try await Task.sleep(for:.milliseconds(90)) } catch { return }
                guard let self, !Task.isCancelled, selectedTaskID == id, !collapsed,
                      !hasManualCardSize(id), measuredProjects[id] == current else { return }
                pendingAttachedFit = nil
                applyAttachedHeight(fitting, to:id)
            }
            return
        }
        applyAttachedHeight(fitting, to:id)
    }

    private func applyAttachedHeight(_ fitting: CGFloat, to id: UUID) {
        guard measuredProjects[id] != fitting else { return }
        let previous = windowSize
        measuredProjects[id] = fitting
        // This measurement describes the open viewport, not the authored project.
        if previous != windowSize { onResize?(windowSize) }
    }

    func setAttachedCardSize(_ size: NSSize?, for id: UUID) {
        if selectedTaskID == id { pendingAttachedFit?.cancel() }
        if attachedCardSizes[id] != size {
            attachedCardSizes[id] = size
            AttachedCardSize.save(attachedCardSizes, in: preferences)
        }
        if selectedSideTask?.id == id && !collapsed { onResize?(windowSize) }
    }
}

/// Only the two free sides and their common corner handle a drag. WebKit
/// keeps the entire interior, and moving the strip uses its own grip.
struct AttachedCardResizeArea: NSViewRepresentable {
    let model: AppModel
    let id: UUID
    let visible: Bool

    func makeNSView(context: Context) -> Area { Area() }

    func updateNSView(_ view: Area, context: Context) {
        view.model = model
        view.id = id
        let layout = model.shellLayout
        view.left = layout.edge == .left || (layout.edge != .right && layout.corner.right)
        view.bottom = layout.edge == .below || (layout.edge != .above && layout.corner.top)
        view.showGrip = visible
    }

    static func dismantleNSView(_ view: Area, coordinator: ()) { view.end(cancel: true) }

    final class Area: NSView {
        weak var model: AppModel?
        var id = UUID()
        var left = false { didSet { if left != oldValue { invalidate() } } }
        var bottom = true { didSet { if bottom != oldValue { invalidate() } } }
        var showGrip = false { didSet { if showGrip != oldValue { needsDisplay = true } } }
        private struct Drag {
            let start: NSPoint
            let size: NSSize
            let limit: NSSize
            let x: CGFloat
            let y: CGFloat
        }
        private var drag: Drag?
        var dragging: Bool { drag != nil }
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        private var corner: NSRect {
            NSRect(x: left ? 0 : bounds.width - 16, y: bottom ? bounds.height - 16 : 0, width: 16, height: 16)
        }
        private var side: NSRect {
            NSRect(x: left ? 0 : bounds.width - 5, y: 16, width: 5, height: max(0, bounds.height - 32))
        }
        private var endEdge: NSRect {
            NSRect(x: 16, y: bottom ? bounds.height - 5 : 0, width: max(0, bounds.width - 32), height: 5)
        }
        private func invalidate() {
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
        override func hitTest(_ point: NSPoint) -> NSView? {
            let p = convert(point, from: superview)
            return corner.contains(p) || side.contains(p) || endEdge.contains(p) ? self : nil
        }
        override func resetCursorRects() {
            super.resetCursorRects()
            if #available(macOS 15, *) {
                let position: NSCursor.FrameResizePosition = bottom ? (left ? .bottomLeft : .bottomRight)
                                                                   : (left ? .topLeft : .topRight)
                addCursorRect(corner, cursor: .frameResize(position: position, directions: .all))
                addCursorRect(side, cursor: .frameResize(position: left ? .left : .right, directions: .all))
                addCursorRect(endEdge, cursor: .frameResize(position: bottom ? .bottom : .top, directions: .all))
            } else {
                addCursorRect(corner, cursor: .crosshair)
                addCursorRect(side, cursor: .resizeLeftRight)
                addCursorRect(endEdge, cursor: .resizeUpDown)
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard showGrip || dragging else { return }
            let path = NSBezierPath()
            path.lineCapStyle = .round
            func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
                NSPoint(x: left ? x : bounds.width - x, y: bottom ? bounds.height - y : y)
            }
            for length: CGFloat in [10, 14] {
                path.move(to: point(6, length))
                path.line(to: point(length, 6))
            }
            NSColor.white.withAlphaComponent(0.54).setStroke()
            path.lineWidth = 2.5
            path.stroke()
            NSColor.black.withAlphaComponent(0.36).setStroke()
            path.lineWidth = 1.25
            path.stroke()
        }

        override func mouseDown(with event: NSEvent) {
            guard let model, let window, model.selectedSideTask?.id == id else { return }
            let point = convert(event.locationInWindow, from: nil)
            let frame = model.shellLayout.content
            let display = (window.delegate as? AppDelegate)?.capsuleDisplays().first { $0.owns(frame) }
            let screen = (display?.visible ?? window.screen?.visibleFrame ?? frame).insetBy(dx: 8, dy: 8)
            // Stop at the outer edge of this display. Fitting an oversized
            // request afterwards would shift the strip out from under the pointer.
            let feedback = model.feedback == nil ? 0 : model.feedbackSize.height
            let size = NSSize(width: frame.width, height: frame.height - feedback)
            let limit = NSSize(width: max(size.width, left ? frame.maxX - screen.minX : screen.maxX - frame.minX),
                               height: max(size.height, (bottom ? frame.maxY - screen.minY : screen.maxY - frame.minY) - feedback))
            drag = Drag(start: window.convertPoint(toScreen: event.locationInWindow), size: size, limit: limit,
                        x: endEdge.contains(point) ? 0 : left ? -1 : 1,
                        y: side.contains(point) ? 0 : bottom ? -1 : 1)
            window.makeFirstResponder(self)
            model.controlInteraction(true)
            needsDisplay = true
        }

        override func mouseDragged(with event: NSEvent) {
            guard let drag, let model, let window, model.selectedSideTask?.id == id else { return }
            let point = window.convertPoint(toScreen: event.locationInWindow)
            let dx = (point.x - drag.start.x) * drag.x, dy = (point.y - drag.start.y) * drag.y
            guard model.resizingCard != nil || hypot(dx, dy) >= 2 else { return }
            let minimum = AttachedCardSize.minimum
            var size = NSSize(width: min(drag.limit.width, max(minimum.width, (drag.size.width + dx).rounded())),
                              height: min(drag.limit.height, max(minimum.height, (drag.size.height + dy).rounded())))
            if event.modifierFlags.contains(.shift) {
                let height = drag.size.height - AttachedCardSize.title
                let delta = abs(dx / drag.size.width) > abs(dy / height) ? dx / drag.size.width : dy / height
                let low = max(minimum.width / drag.size.width, (minimum.height - AttachedCardSize.title) / height)
                let scale = min(drag.limit.width / drag.size.width, (drag.limit.height - AttachedCardSize.title) / height,
                                max(low, 1 + delta))
                size = NSSize(width: (drag.size.width * scale).rounded(), height: (height * scale).rounded() + AttachedCardSize.title)
            }
            guard model.resizingCard?.size != size else { return }
            model.resizingCard = (id, size)
            model.onResize?(model.windowSize)
        }

        override func mouseUp(with event: NSEvent) {
            let reset = drag != nil && event.clickCount == 2 && model?.resizingCard == nil &&
                corner.contains(convert(event.locationInWindow, from: nil))
            end(cancel: false)
            if reset { model?.setAttachedCardSize(nil, for: id) }
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 && dragging { end(cancel: true) } else { super.keyDown(with: event) }
        }
        func end(cancel: Bool) {
            guard drag != nil, let model else { return }
            drag = nil
            defer { model.controlInteraction(false); needsDisplay = true }
            guard model.resizingCard?.id == id else { return }
            model.resizingCard = nil
            guard model.selectedSideTask?.id == id && !model.collapsed && !model.showingWeb else { return }
            if cancel {
                model.onResize?(model.windowSize)
            } else {
                var size = model.shellLayout.content.size
                if model.feedback != nil { size.height -= model.feedbackSize.height }
                model.setAttachedCardSize(size, for: id)
            }
        }
    }
}
