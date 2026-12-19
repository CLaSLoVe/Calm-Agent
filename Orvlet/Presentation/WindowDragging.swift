import AppKit
import Combine
import SwiftUI

enum CardModifierAction {
    case standard, close, trash

    init(_ flags: NSEvent.ModifierFlags) {
        switch flags.intersection([.command, .shift, .option, .control]) {
        case [.command, .shift]: self = .trash
        case .command: self = .close
        default: self = .standard
        }
    }

    func resolved(protected: Bool) -> Self {
        self == .trash && protected ? .close : self
    }
}

struct CardTitleState: Equatable {
    var visible = false
    var modifier = CardModifierAction.standard
    var shortcuts = false
}

/// One observer for the current pointer and any uninterrupted series of Command-clicks.
@MainActor
final class CardTitleBars {
    fileprivate let areas = NSHashTable<CardModifierTracker.Area>.weakObjects()
    fileprivate private(set) weak var hovered: CardModifierTracker.Area?
    fileprivate private(set) var flags: NSEvent.ModifierFlags = []
    fileprivate private(set) var closing = false
    private var monitor: Any?
    private var timer: Timer?

    fileprivate func enter(_ area: CardModifierTracker.Area, flags: NSEvent.ModifierFlags) {
        if let old = hovered, old !== area { leave(old) }
        hovered = area
        update(flags)
        observe()
    }

    fileprivate func leave(_ area: CardModifierTracker.Area) {
        guard hovered === area else { return }
        hovered = nil
        area.scheduleHide()
        stopIfIdle()
    }

    func pointerOver(_ window: NSWindow) -> Bool { hovered?.window === window }

    func didCloseWithCommand() {
        guard !closing else { return }
        closing = true
        areas.allObjects.forEach { $0.refresh() }
        observe()
    }

    private func update(_ flags: NSEvent.ModifierFlags) {
        self.flags = flags
        if closing && !flags.contains(.command) {
            closing = false
            areas.allObjects.forEach { $0.refresh() }
            stopIfIdle()
        } else {
            hovered?.refresh()
        }
    }

    private func observe() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.update(event.modifierFlags)
            return event
        }
        // Nonactivating panels don't always receive key-up. Offscreen checks
        // use their own events and never sample the user's keyboard.
        guard !CommandLine.arguments.contains("--background-checks") else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.075, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.flags != NSEvent.modifierFlags else { return }
                self.update(NSEvent.modifierFlags)
            }
        }
    }

    private func stopIfIdle() {
        guard hovered == nil, !closing else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        timer?.invalidate()
        timer = nil
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        timer?.invalidate()
    }
}

struct CardModifierTracker: NSViewRepresentable {
    let bars: CardTitleBars
    @Binding var state: CardTitleState

    func makeNSView(context: Context) -> Area {
        let area = Area()
        area.bars = bars
        bars.areas.add(area)
        area.addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: area))
        return area
    }

    func updateNSView(_ area: Area, context: Context) {
        area.changed = { [binding = $state] value in
            if binding.wrappedValue != value { binding.wrappedValue = value }
        }
    }

    static func dismantleNSView(_ area: Area, coordinator: ()) {
        area.changed = nil
        area.bars?.areas.remove(area)
        area.stop()
    }

    final class Area: NSView {
        weak var bars: CardTitleBars?
        var changed: ((CardTitleState) -> Void)?
        private var revealed = false
        private var hide: Task<Void, Never>?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func mouseEntered(with event: NSEvent) {
            hide?.cancel()
            bars?.enter(self, flags: event.modifierFlags)
        }

        override func mouseExited(with event: NSEvent) { bars?.leave(self) }

        func refresh() {
            guard let bars else { return }
            let inside = bars.hovered === self
            if inside && !bars.flags.contains(.command) { revealed = true }
            let visible = revealed || bars.closing
            let modifier: CardModifierAction = inside && visible
                ? CardModifierAction(bars.flags) : (bars.closing ? .close : .standard)
            changed?(CardTitleState(visible: visible, modifier: modifier, shortcuts: inside && modifier != .standard))
        }

        func scheduleHide() {
            refresh()
            guard revealed else { return }
            hide?.cancel()
            hide = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, bars?.hovered !== self else { return }
                revealed = false
                refresh()
                if let window, let manager = window.delegate as? FloatingTaskWindows {
                    manager.finishDeferredFit(of: window)
                }
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { stop() }
            super.viewWillMove(toWindow: newWindow)
        }

        func stop() {
            bars?.leave(self)
            hide?.cancel()
            revealed = false
        }
    }
}

struct CardCornerButton: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    let floating: Bool
    let modifier: CardModifierAction

    private func icon(for action: CardModifierAction) -> (symbol: String, label: String, id: String) {
        switch action {
        case .standard: ("chevron.down", model.userText("折叠", "Collapse"), "return")
        case .close: ("xmark", model.userText("关闭", "Close"), "close")
        case .trash: ("trash", model.deleteTaskLabel, "trash")
        }
    }

    var body: some View {
        let prefix = floating ? "floating-" : "attached-"
        let owner = model.capsuleOwner(task.id)
        let action = modifier.resolved(protected: model.isFavoriteCard(owner))
        let icon = icon(for: action)
        Button {
            // A stale preview must never turn a plain click into a deletion.
            if let event = NSApp.currentEvent, event.type == .leftMouseUp,
               CardModifierAction(event.modifierFlags) != modifier { return }
            guard floating ? model.detachedIDs.contains(task.id) : model.selectedSideTask?.id == task.id else { return }
            switch action {
            case .standard:
                if floating { model.foldLibraryCard(task.id) } else { model.collapse() }
            case .close:
                model.closeTaskTool(task.id)
                // A failed save leaves the card open and must not start a sequence.
                if model.work.view(task.id)?.closed == true || !model.sideTasks.contains(where: { $0.id == task.id }) {
                    model.floatingWindows.titleBars.didCloseWithCommand()
                }
            case .trash: model.scheduleCardTrash(task.id, owner: owner)
            }
        } label: {
            Image(systemName: icon.symbol)
                .font(.system(size: floating ? 11 : 10, weight: .medium))
                .frame(width: 24, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(CalmButtonStyle()).focusable(false)
        .disabled(action == .trash && InstalledProject.ids.contains(owner))
        .help(icon.label).accessibilityLabel(icon.label).accessibilityIdentifier(prefix + icon.id)
    }
}

typealias TaskDropHandler = (CardModifierAction, NSPoint) -> Void

struct TaskDragAppearance {
    let title: String
    let symbol: String
    let accent: Color
    let detachLabel: String
    let closeLabel: String
    let trashLabel: String
    let fartherLabel: String
    let protected: Bool
    let reducedMotion: Bool
}

extension AppModel {
    func outsideDropHandler(for capsule: UUID) -> TaskDropHandler {
        let owner = capsuleOwner(capsule)
        return { [weak self] intent, point in
            guard let self, capsuleOwner(capsule) == owner else { return }
            switch intent.resolved(protected: isFavoriteCard(owner)) {
            case .standard: detachTask(capsule, at: point)
            case .close: closeTaskTool(capsule)
            case .trash: scheduleCardTrash(capsule, owner: owner)
            }
        }
    }

    func dragAppearance(_ id: UUID) -> TaskDragAppearance {
        let task = sideTasks.first { $0.id == id }
        return TaskDragAppearance(
            title: task?.kind == .timer ? "Timer" : task?.title ?? "Task", symbol: task?.symbol ?? "square", accent: accent,
            detachLabel: settings.commandBarLanguage.text("松开以独立显示", "Release to open in window"),
            closeLabel: settings.commandBarLanguage.text("松开以关闭", "Release to close"),
            trashLabel: InstalledProject.ids.contains(capsuleOwner(id))
                ? userText("无法移入回收站", "Can’t move to Trash")
                : userText("松开以移入回收站", "Release to move to Trash"),
            fartherLabel: userText("再往外拖一点", "Drag farther out"),
            protected: isFavoriteCard(capsuleOwner(id)),
            reducedMotion: motionReduced)
    }
}

struct TaskDragSourceMarker: NSViewRepresentable {
    let id: UUID
    let reorder: (CGPoint) -> Bool
    final class Marker: NSView {
        var reorder: ((CGPoint) -> Bool)?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {
        view.identifier = NSUserInterfaceItemIdentifier(id.uuidString)
        view.reorder = reorder
    }
}

private final class TaskDragPreviewState: ObservableObject {
    enum Hint: Equatable {
        case hidden, farther, release(CardModifierAction)
    }
    @Published var hint: Hint = .hidden
    var intent: CardModifierAction? {
        guard case let .release(action) = hint else { return nil }
        return action
    }
}

private struct TaskDragPreview: View {
    let appearance: TaskDragAppearance
    let image: NSImage?
    @ObservedObject var state: TaskDragPreviewState
    private var hint: (label: String, symbol: String) {
        switch state.hint {
        case .farther: (appearance.fartherLabel, "hand.draw")
        case .release(.trash): (appearance.trashLabel, "trash")
        case .release(.close): (appearance.closeLabel, "xmark.circle")
        case .release(.standard), .hidden: (appearance.detachLabel, "macwindow.badge.plus")
        }
    }
    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable()
                    .mask { RoundedRectangle(cornerRadius: 9).inset(by: 2).blur(radius: 0.6) }
            } else {
                HStack(spacing: 6) {
                    CalmGlyph(symbol: appearance.symbol, accent: appearance.accent)
                    Text(appearance.title).font(.system(size: 11, weight: .medium, design: .rounded)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.padding(.horizontal, 6)
            }
        }
        .frame(width: CalmVisualStyle.rowWidth, height: CalmVisualStyle.rowHeight)
        .overlay(alignment: .bottom) {
            Label(hint.label, systemImage: hint.symbol)
                .font(.system(size: 10, weight: .medium)).padding(.horizontal, 7).padding(.vertical, 3)
                .fixedSize().background(.regularMaterial, in: Capsule())
                .offset(y: 23)
                .calmOpacity(state.hint == .hidden ? 0 : 1, reduced: appearance.reducedMotion || state.hint == .hidden)
        }
    }
}

private final class PeelPreviewView: NSView {
    var displacement = NSSize.zero { didSet { needsDisplay = true } }
    var cardCenter = NSPoint(x: PeelPreviewView.previewSize.width / 2, y: PeelPreviewView.previewSize.height / 2) {
        didSet {
            subviews.first?.setFrameOrigin(NSPoint(x: cardCenter.x - bounds.midX, y: cardCenter.y - bounds.midY))
            needsDisplay = true
        }
    }
    private let appearanceStyle: TaskDragAppearance
    private let material: NSColor?
    private let state: TaskDragPreviewState
    init(appearance: TaskDragAppearance, image: NSImage?, material: NSColor?, state: TaskDragPreviewState) {
        self.appearanceStyle = appearance
        self.material = material
        self.state = state
        super.init(frame: NSRect(origin: .zero, size: Self.previewSize))
        let content = NSHostingView(rootView: TaskDragPreview(appearance: appearance, image: image, state: state))
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }
    required init?(coder: NSCoder) { return nil }
    static let previewSize = NSSize(width: 244, height: 148)

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let size = NSSize(width: CalmVisualStyle.rowWidth, height: CalmVisualStyle.rowHeight)
        let card = CGRect(x: cardCenter.x - size.width / 2, y: cardCenter.y - size.height / 2,
                          width: size.width, height: size.height)
        let dx = displacement.width, dy = displacement.height
        let peel = min(1, hypot(dx / (size.width + 22), dy / (size.height + 22)))
        let path: NSBezierPath
        if !appearanceStyle.reducedMotion && peel > 0 && peel < 1 {
            let remaining = 1 - peel * peel * (3 - 2 * peel)
            let width = max(0.01, size.width * remaining), height = max(0.01, size.height * remaining)
            let source = CGRect(x: cardCenter.x - dx * 0.94 - width / 2,
                                y: cardCenter.y - dy * 0.94 - height / 2, width: width, height: height)
            let smoothing = 20 * sqrt(remaining) * min(1, peel / 0.2)
            path = Self.joinedOutline(card: card, source: source, smoothing: max(0.01, smoothing))
        } else {
            path = NSBezierPath(roundedRect: card, xRadius: 10, yRadius: 10)
        }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let fill = material ?? NSColor(CalmVisualStyle.windowFill(dark ? .dark : .light))
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.18 : 0.08)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1.5)
        shadow.set()
        fill.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor(appearanceStyle.accent).withAlphaComponent(state.intent != nil ? 0.48 : 0.14).setStroke()
        path.lineWidth = 0.65
        path.lineJoinStyle = .round
        path.stroke()
    }

    private static func joinedOutline(card: CGRect, source: CGRect, smoothing: CGFloat) -> NSBezierPath {
        let box = card.union(source).insetBy(dx: -smoothing / 4 - 3, dy: -smoothing / 4 - 3)
        let pitch: CGFloat = 2
        let columns = Int(ceil(box.width / pitch)) + 1, rows = Int(ceil(box.height / pitch)) + 1
        func distance(_ x: CGFloat, _ y: CGFloat, _ r: CGRect, _ radius: CGFloat) -> CGFloat {
            let qx = abs(x - r.midX) - r.width / 2 + radius, qy = abs(y - r.midY) - r.height / 2 + radius
            return hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - radius
        }
        let radius = min(10, source.height / 2, source.width / 2)
        var samples = [CGFloat](repeating: 0, count: columns * rows)
        for y in 0..<rows {
            for x in 0..<columns {
                let px = box.minX + CGFloat(x) * pitch, py = box.minY + CGFloat(y) * pitch
                let a = distance(px, py, card, 10), b = distance(px, py, source, radius)
                let overlap = max(0, smoothing - abs(a - b))
                samples[y * columns + x] = min(a, b) - overlap * overlap / (4 * smoothing)
            }
        }
        var points = [Int: NSPoint](), neighbors = [Int: [Int]]()
        func crossing(_ edge: Int, vertical: Bool) -> Int {
            let key = 2 * edge + (vertical ? 1 : 0)
            if points[key] == nil {
                let a = samples[edge], b = samples[edge + (vertical ? columns : 1)], t = a / (a - b)
                points[key] = NSPoint(x: box.minX + (CGFloat(edge % columns) + (vertical ? 0 : t)) * pitch,
                                      y: box.minY + (CGFloat(edge / columns) + (vertical ? t : 0)) * pitch)
            }
            return key
        }
        func connect(_ a: Int, _ b: Int) {
            neighbors[a, default: []].append(b)
            neighbors[b, default: []].append(a)
        }
        for y in 0..<(rows - 1) {
            for x in 0..<(columns - 1) {
                let i = y * columns + x
                let a = samples[i], b = samples[i + 1], c = samples[i + columns + 1], d = samples[i + columns]
                let ab = (a < 0) != (b < 0), bc = (b < 0) != (c < 0)
                let cd = (c < 0) != (d < 0), da = (d < 0) != (a < 0)
                guard ab || bc || cd || da else { continue }
                var edges = [Int]()
                if ab { edges.append(crossing(i, vertical: false)) }
                if bc { edges.append(crossing(i + 1, vertical: true)) }
                if cd { edges.append(crossing(i + columns, vertical: false)) }
                if da { edges.append(crossing(i, vertical: true)) }
                if edges.count == 4 && (a < 0) != (a + b + c + d < 0) { edges.swapAt(1, 3) }
                connect(edges[0], edges[1])
                if edges.count == 4 { connect(edges[2], edges[3]) }
            }
        }
        let path = NSBezierPath()
        path.windingRule = .evenOdd
        var seen = Set<Int>()
        for start in points.keys where !seen.contains(start) {
            path.move(to: points[start]!)
            var node = start
            while seen.insert(node).inserted, let next = neighbors[node]?.first(where: { !seen.contains($0) }) {
                path.line(to: points[next]!)
                node = next
            }
            path.close()
        }
        return path
    }
}

struct CardCommands: View {
    let model: AppModel
    let id: UUID

    var pinAction: Action? = nil
    var usageVisible: Binding<Bool>? = nil
    var includeChat = true
    var includeOriginal = true
    var showsDeletion = true

    var forMoreMenu: Self {
        var commands = self
        commands.includeChat = false
        commands.includeOriginal = false
        commands.showsDeletion = false
        return commands
    }

    struct Action: Identifiable {
        let id: String
        let perform: () -> Void
    }

    private var usageAction: Action? {
        guard let usageVisible, model.sideTasks.first(where: { $0.id == id })?.taskSurface?.markup.usage != nil
        else { return nil }
        let label = usageVisible.wrappedValue ? model.userText("收起使用方法", "Hide instructions") :
            model.userText("使用方法", "How to use")
        return Action(id: label) {
            usageVisible.wrappedValue.toggle()
        }
    }

    var actions: [Action] {
        let language = model.settings.commandBarLanguage
        let owner = model.capsuleOwner(id)
        return [
            includeChat ? Action(id: language.text("打开对话", "Open chat")) { model.openTaskConversation(owner) } : usageAction,
            pinAction,
            includeOriginal && model.libraryHasOriginal(owner) ? Action(id: language.text("打开原件", "Open original")) {
                model.openTaskFromDoubleClick(owner)
            } : nil,
            Action(id: model.favoriteActionLabel(removing: model.isFavoriteCard(owner))) {
                model.favoriteLibraryCards([owner], !model.isFavoriteCard(owner))
            },
            Action(id: language.text("重命名…", "Rename…")) { model.promptLibraryRename(owner) },
            Action(id: language.text("关闭", "Close")) { model.closeTaskTool(id) },
        ].compactMap { $0 }
    }

    var canDelete: Bool {
        let owner = model.capsuleOwner(id)
        return showsDeletion && !InstalledProject.ids.contains(owner) && !model.isFavoriteCard(owner)
    }

    var delete: Action {
        let owner = model.capsuleOwner(id)
        return Action(id: model.deleteTaskLabel) {
            model.scheduleCardTrash(id, owner: owner)
        }
    }

    var body: some View {
        ForEach(actions) { action in Button(action.id, action: action.perform) }
        if canDelete {
            Divider()
            Button(delete.id, role: .destructive, action: delete.perform)
        }
    }
}

struct WindowDragArea: NSViewRepresentable {
    var cardCommands: CardCommands? = nil
    var excludedRects: [CGRect] = []
    var onClick: (() -> Void)? = nil
    var onDoubleClick: (() -> Void)? = nil
    var delaySingleClick = false
    var allowsWindowDrag = true
    var onOutsideDrop: TaskDropHandler? = nil
    var taskID: UUID? = nil
    var taskPreview: TaskDragAppearance? = nil
    var dragging: (Bool) -> Void = { _ in }
    var dragPosition: ((CGPoint) -> Void)?
    var edge: CapsuleEdge?
    var moveDock: ((EdgeMove) -> Void)?
    var enabled = true
    var pressed: (Bool) -> Void = { _ in }
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {
        view.cardCommands = cardCommands
        view.excludedRects = excludedRects
        view.onClick = onClick
        view.onDoubleClick = onDoubleClick
        view.delaySingleClick = delaySingleClick
        view.allowsWindowDrag = allowsWindowDrag
        view.enabled = enabled
        view.pressed = pressed
        view.onOutsideDrop = onOutsideDrop
        view.taskPreview = taskPreview
        view.dragging = dragging
        view.dragPosition = dragPosition
        view.edge = edge
        view.moveDock = moveDock
        view.identifier = taskID.map { NSUserInterfaceItemIdentifier($0.uuidString) }
    }
    class DragView: NSView {
        var cardCommands: CardCommands?
        var dragPosition: ((CGPoint) -> Void)?
        var edge: CapsuleEdge?
        var moveDock: ((EdgeMove) -> Void)?
        private var edgeDrag: EdgeCardDrag?
        private var movingDock: ((EdgeMove) -> Void)?

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let cardCommands else { return super.menu(for: event) }
            let menu = NSMenu()
            func add(_ command: CardCommands.Action) {
                let item = menu.addItem(withTitle: command.id, action: #selector(chooseCardCommand(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = command
            }
            for command in cardCommands.actions { add(command) }
            if cardCommands.canDelete {
                menu.addItem(.separator())
                add(cardCommands.delete)
            }
            return menu
        }

        @objc private func chooseCardCommand(_ item: NSMenuItem) {
            (item.representedObject as? CardCommands.Action)?.perform()
        }

        var excludedRects: [CGRect] = []
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            let topLeft = NSPoint(x: local.x, y: isFlipped ? local.y : bounds.height - local.y)
            guard !excludedRects.contains(where: { $0.contains(topLeft) }) else { return nil }
            return super.hitTest(point)
        }
        private static weak var pendingClickOwner: DragView?
        static func cancelPendingClicks() {
            pendingClickOwner?.pendingClick?.cancel()
            pendingClickOwner?.pendingClick = nil
            pendingClickOwner = nil
        }
        var onOutsideDrop: TaskDropHandler?
        var onClick: (() -> Void)?
        var onDoubleClick: (() -> Void)?
        var delaySingleClick = false
        var allowsWindowDrag = true
        private var pendingClick: Task<Void, Never>?
        var enabled = true
        var pressed: (Bool) -> Void = { _ in }
        var taskPreview: TaskDragAppearance?
        var dragging: (Bool) -> Void = { _ in }
        private(set) var dragPreviewPanel: NSPanel?
        private var activeDrop: TaskDropHandler?
        private var activePreview: TaskDragAppearance?
        private var lastDragPoint: NSPoint?
        var outsideDropArmed: Bool { previewState.intent != nil }
        var closeArmed: Bool { previewState.intent == .close }
        private var previewState = TaskDragPreviewState()
        private weak var compactSource: TaskDragSourceMarker.Marker?
        private let previewMotion = CalmMotionDriver()
        private var previewHome = NSPoint.zero
        private var previewCenter = NSPoint.zero
        private var startPoint: NSPoint?
        private weak var movingPanel: ShellPanel?
        private func endWindowMove() {
            movingPanel?.moveInteraction(false)
            movingPanel = nil
        }
        private var startOrigin: NSPoint = .zero
        private(set) var didDrag = false
        override var acceptsFirstResponder: Bool { (onClick != nil || onOutsideDrop != nil || moveDock != nil) && enabled }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard enabled, let window else { return }
            Self.cancelPendingClicks()
            clearPreview()
            activeDrop = onOutsideDrop
            activePreview = taskPreview
            edgeDrag = edge.map { EdgeCardDrag(edge: $0) }
            if activeDrop != nil || moveDock != nil { window.makeFirstResponder(self) }
            startPoint = window.convertPoint(toScreen: event.locationInWindow)
            startOrigin = window.frame.origin
            didDrag = false
            pressed(true)
        }
        override func mouseDragged(with event: NSEvent) {
            guard let startPoint, let window else { return }
            let point = window.convertPoint(toScreen: event.locationInWindow)
            let dx = point.x - startPoint.x
            let dy = point.y - startPoint.y
            guard didDrag || hypot(dx, dy) >= 5 else { return }
            let firstDrag = !didDrag
            didDrag = true
            pressed(false)
            // A protected title can be dragged out to close. Plain title drags still move the window.
            if firstDrag, activeDrop == nil, allowsWindowDrag, moveDock == nil,
               CardModifierAction(event.modifierFlags) == .trash, let commands = cardCommands,
               commands.model.isFavoriteCard(commands.model.capsuleOwner(commands.id)) {
                activeDrop = commands.model.outsideDropHandler(for: commands.id)
                activePreview = commands.model.dragAppearance(commands.id)
                window.makeFirstResponder(self)
            }
            if activeDrop != nil {
                edgeDrag?.track(NSPoint(x: dx, y: dy))
                if firstDrag { beginPreview(at: startPoint) }
                if let source = compactSource, edgeDrag == nil || edgeDrag?.direction == .along {
                    dragPosition?(source.convert(event.locationInWindow, from: nil))
                }
                lastDragPoint = point
                updateHint(dropHint(at: point, flags: event.modifierFlags))
                let sorting = edgeDrag?.direction == .along
                positionPreview(at: NSPoint(x: previewHome.x + (sorting && edgeDrag?.edge.vertical == true ? 0 : dx),
                                            y: previewHome.y + (sorting && edgeDrag?.edge.vertical == false ? 0 : dy)))
                setDragCursor(.closedHand)
                return
            }
            if firstDrag { movingDock = moveDock }
            if let movingDock {
                movingDock(.drag(start: startPoint, point: point))
                setDragCursor(.closedHand)
                return
            }
            guard allowsWindowDrag else { return }
            if firstDrag {
                movingPanel = window as? ShellPanel
                movingPanel?.moveInteraction(true)
            }
            window.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
        }
        private func updateHint(_ hint: TaskDragPreviewState.Hint) {
            guard previewState.hint != hint else { return }
            previewState.hint = hint
            dragPreviewPanel?.contentView?.needsDisplay = true
        }
        override func flagsChanged(with event: NSEvent) {
            // A keyboard event can report (0, 0) while the pointer is still outside.
            if activeDrop != nil, let point = lastDragPoint {
                updateHint(dropHint(at: point, flags: event.modifierFlags))
            }
            super.flagsChanged(with: event)
        }
        private func dropHint(at point: NSPoint, flags: NSEvent.ModifierFlags) -> TaskDragPreviewState.Hint {
            guard let window, let startPoint else { return .hidden }
            let action = CardModifierAction(flags)
            if let edgeDrag, !edgeDrag.opens(NSPoint(x: point.x - startPoint.x, y: point.y - startPoint.y)) {
                return .hidden
            }
            // Only detaching from a docked row accepts a short pull.
            if window.frame.insetBy(dx: -28, dy: -28).contains(point) {
                if edgeDrag != nil && action == .standard { return .release(.standard) }
                return edgeDrag != nil || !window.frame.contains(point) ? .farther : .hidden
            }
            // Releasing the modifiers on a title cancels closing without detaching the card.
            if onOutsideDrop == nil && action == .standard { return .hidden }
            return .release(action.resolved(protected: activePreview?.protected == true))
        }
        override func mouseUp(with event: NSEvent) {
            guard startPoint != nil else { return }
            defer { didDrag = false }
            let release = didDrag ? window?.convertPoint(toScreen: event.locationInWindow) : nil
            if activeDrop != nil, let release {
                updateHint(dropHint(at: release, flags: event.modifierFlags))
            }
            startPoint = nil
            pressed(false)
            setDragCursor(.arrow)
            endWindowMove()
            if let movingDock {
                self.movingDock = nil
                if let release { movingDock(.drop(at: release)) }
                else { movingDock(.cancel) }
                return
            }
            if let release, let shell = window as? ShellPanel, let owner = shell.delegate as? AppDelegate {
                owner.finishCapsuleDrag(at: release)
            }
            if didDrag, activeDrop != nil {
                let drop = enabled && outsideDropArmed ? release : nil
                if enabled, drop == nil, edgeDrag == nil || edgeDrag?.direction == .along, let source = compactSource,
                   source.reorder?(source.convert(event.locationInWindow, from: nil)) == true {
                    clearPreview()
                } else {
                    finishPreview(drop: drop, intent: previewState.intent ?? .standard)
                }
                return
            }
            if enabled && !didDrag && bounds.contains(convert(event.locationInWindow, from: nil)) {
                if event.clickCount >= 2, let onDoubleClick {
                    onDoubleClick()
                } else if event.clickCount == 2, onClick == nil, let window,
                          let windows = window.delegate as? FloatingTaskWindows {
                    windows.restoreDefaultSize(of: window)
                } else if delaySingleClick, onDoubleClick != nil, let onClick {
                    Self.pendingClickOwner = self
                    pendingClick = Task { @MainActor [weak self] in
                        do {
                            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                            guard let self, self.enabled, self.window != nil,
                                Self.pendingClickOwner === self
                            else { return }
                            Self.pendingClickOwner = nil
                            self.pendingClick = nil
                            onClick()
                        } catch {}
                    }
                } else {
                    onClick?()
                }
            }
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 {
                Self.cancelPendingClicks()
            }
            if event.keyCode == 53, startPoint != nil {
                endWindowMove()
                cancelDockMove()
                startPoint = nil
                didDrag = false
                pressed(false)
                setDragCursor(.arrow)
                finishPreview(drop: nil)
                return
            }
            if enabled && (event.keyCode == 49 || event.keyCode == 36) {
                onClick?()
            } else {
                super.keyDown(with: event)
            }
        }
        private func setDragCursor(_ cursor: NSCursor) {
            if !CommandLine.arguments.contains("--background-checks") { cursor.set() }
        }
        private func beginPreview(at point: NSPoint) {
            guard let appearance = activePreview, let window, let root = window.contentView else { return }
            let grab = window.convertPoint(fromScreen: point)
            func marker(in view: NSView) -> TaskDragSourceMarker.Marker? {
                if let marker = view as? TaskDragSourceMarker.Marker, marker.identifier == identifier,
                    marker.bounds.contains(marker.convert(grab, from: nil)) { return marker }
                for child in view.subviews {
                    if let match = marker(in: child) { return match }
                }
                return nil
            }
            var image: NSImage?
            var material: NSColor?
            previewHome = point
            if let source = marker(in: root) {
                compactSource = source
                let rect = source.convert(source.bounds, to: root)
                let screenRect = window.convertToScreen(root.convert(rect, to: nil))
                previewHome = NSPoint(x: screenRect.midX, y: screenRect.midY)
                if dragPosition == nil, let bitmap = root.bitmapImageRepForCachingDisplay(in: rect) {
                    root.cacheDisplay(in: rect, to: bitmap)
                    let snapshot = NSImage(size: rect.size)
                    snapshot.addRepresentation(bitmap)
                    image = snapshot
                    material = bitmap.colorAt(x: min(bitmap.pixelsWide - 1, max(1, bitmap.pixelsWide / 32)),
                                              y: bitmap.pixelsHigh / 2)
                }
            }
            previewState = TaskDragPreviewState()
            let content = PeelPreviewView(appearance: appearance, image: image, material: material, state: previewState)
            let panel = NSPanel(contentRect: content.bounds, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = window.level
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.appearance = window.effectiveAppearance
            panel.contentView = content
            dragPreviewPanel = panel
            positionPreview(at: previewHome)
            panel.orderFrontRegardless()
            dragging(true)
        }
        private func positionPreview(at center: NSPoint) {
            guard let panel = dragPreviewPanel, let content = panel.contentView as? PeelPreviewView else { return }
            var card = center
            var origin = NSPoint(x: card.x - content.bounds.midX, y: card.y - content.bounds.midY)
            if let source = window, NSScreen.screens.contains(where: { $0.frame.intersects(source.frame) }),
                let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? source.screen
            {
                let visible = screen.visibleFrame
                let marginX = CalmVisualStyle.rowWidth / 2 + 4
                let marginY = CalmVisualStyle.rowHeight / 2 + 4
                let hintHeight: CGFloat = previewState.hint == .hidden ? 0 : 23
                card.x = min(max(card.x, visible.minX + marginX), visible.maxX - marginX)
                card.y = min(max(card.y, visible.minY + marginY + hintHeight), visible.maxY - marginY)
                origin.x = min(max(card.x - content.bounds.midX, visible.minX), visible.maxX - content.bounds.width)
                origin.y = min(max(card.y - content.bounds.midY, visible.minY), visible.maxY - content.bounds.height)
            }
            previewCenter = card
            panel.setFrameOrigin(origin)
            content.cardCenter = NSPoint(x: card.x - origin.x, y: card.y - origin.y)
            content.displacement = NSSize(width: card.x - previewHome.x, height: card.y - previewHome.y)
        }
        private func finishPreview(drop: NSPoint?, intent: CardModifierAction = .standard) {
            let action = activeDrop
            activeDrop = nil
            if let drop {
                clearPreview()
                action?(intent, drop)
                return
            }
            updateHint(.hidden)
            guard let panel = dragPreviewPanel else {
                dragging(false)
                return
            }
            let from = previewCenter
            let target = previewHome
            let reduced = activePreview?.reducedMotion == true
            previewMotion.run(
                duration: reduced ? 0 : 0.24, window: panel,
                update: { [weak self] t in
                    self?.positionPreview(at: NSPoint(x: from.x + (target.x - from.x) * t,
                                                      y: from.y + (target.y - from.y) * t))
                },
                completion: { [weak self] in self?.clearPreview() })
        }
        private func clearPreview() {
            let wasDragging = dragPreviewPanel != nil
            compactSource = nil
            previewMotion.cancel()
            dragPreviewPanel?.orderOut(nil)
            dragPreviewPanel = nil
            activeDrop = nil
            activePreview = nil
            lastDragPoint = nil
            updateHint(.hidden)
            if wasDragging { dragging(false) }
        }
        private func cancelDockMove() {
            let cancel = movingDock
            movingDock = nil
            cancel?(.cancel)
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                if Self.pendingClickOwner === self { Self.cancelPendingClicks() }
                pendingClick?.cancel()
                pendingClick = nil
                pressed(false)
                endWindowMove()
                cancelDockMove()
                startPoint = nil
                didDrag = false
                clearPreview()
            }
            super.viewWillMove(toWindow: newWindow)
        }
    }
}

private struct WindowDragExclusions: PreferenceKey {
    static let defaultValue: [Anchor<CGRect>] = []
    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value += nextValue()
    }
}

extension View {
    func windowDragControl() -> some View {
        anchorPreference(key: WindowDragExclusions.self, value: .bounds) { [$0] }
    }
    func windowDraggableSurface(enabled: Bool = true, commands: CardCommands? = nil) -> some View {
        overlayPreferenceValue(WindowDragExclusions.self) { anchors in
            if enabled {
                GeometryReader { geometry in
                    WindowDragArea(cardCommands: commands, excludedRects: anchors.map { geometry[$0] })
                        .accessibilityHidden(true)
                }
            }
        }
    }
}

struct WindowDragButtonStyle: PrimitiveButtonStyle {
    var onDoubleClick: (() -> Void)? = nil
    var delaySingleClick = false
    var allowsWindowDrag = true
    var moveDock: ((EdgeMove) -> Void)?
    func makeBody(configuration: Configuration) -> some View {
        PressableDragButton(
            configuration: configuration, onDoubleClick: onDoubleClick,
            delaySingleClick: delaySingleClick, allowsWindowDrag: allowsWindowDrag, moveDock: moveDock)
    }
}

private struct PressableDragButton: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let onDoubleClick: (() -> Void)?
    let delaySingleClick: Bool
    let allowsWindowDrag: Bool
    let moveDock: ((EdgeMove) -> Void)?
    @Environment(\.isEnabled) private var enabled
    @Environment(\.calmReducedMotion) private var reduced
    @Environment(\.accessibilityReduceMotion) private var systemReduced
    @State private var pressed = false
    var body: some View {
        configuration.label
            .calmOpacity(pressed ? 0.66 : 1, reduced: reduced || systemReduced, pressed: pressed)
            .contentShape(Rectangle())
            .overlay {
                WindowDragArea(
                    onClick: configuration.trigger, onDoubleClick: onDoubleClick,
                    delaySingleClick: delaySingleClick, allowsWindowDrag: allowsWindowDrag,
                    moveDock: moveDock, enabled: enabled, pressed: { pressed = $0 }
                )
                .accessibilityHidden(true)
            }
            .accessibilityAction { if enabled { configuration.trigger() } }
    }
}

struct TaskCardButtonStyle: PrimitiveButtonStyle {
    let model: AppModel
    let id: UUID
    var opensTask = false
    func makeBody(configuration: Configuration) -> some View {
        PressableTaskCard(configuration: configuration, model: model, id: id, opensTask: opensTask)
    }
}

private struct PressableTaskCard: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let model: AppModel
    let id: UUID
    let opensTask: Bool
    @Environment(\.isEnabled) private var enabled
    @State private var pressed = false
    var body: some View {
        configuration.label
            .calmOpacity(pressed ? 0.66 : 1, reduced: model.motionReduced, pressed: pressed)
            .contentShape(Rectangle())
            .overlay {
                WindowDragArea(
                    onClick: configuration.trigger,
                    onDoubleClick: opensTask ? model.capsuleDoubleClick(id) : nil,
                    delaySingleClick: opensTask && model.taskClickWillCollapse(id),
                    onOutsideDrop: model.outsideDropHandler(for: id), taskID: id,
                    taskPreview: model.dragAppearance(id), dragging: { model.draggingTaskID = $0 ? id : nil },
                    enabled: enabled, pressed: { pressed = $0 }
                ).accessibilityHidden(true)
            }
            .accessibilityAction { if enabled { configuration.trigger() } }
    }
}
