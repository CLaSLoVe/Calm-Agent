import SwiftUI
import WebKit

struct StripSourceBounds: ViewModifier {
    let task: UUID?
    var visible = true
    struct Frames: PreferenceKey {
        static var defaultValue: [UUID?: CGRect] { [:] }
        static func reduce(value: inout [UUID?: CGRect], nextValue: () -> [UUID?: CGRect]) {
            value.merge(nextValue()) { _, next in next }
        }
    }
    func body(content: Content) -> some View {
        content.background {
            GeometryReader { proxy in
                Color.clear.preference(key: Frames.self, value: visible ? [task: proxy.frame(in: .named("compactStrip"))] : [:])
            }
        }
    }
}

struct ShellOutline: InsettableShape {
    var layout: ShellLayout?
    var fullscreen = false
    var unframed = false
    var topTrim: CGFloat = 0
    var insetAmount: CGFloat = 0

    nonisolated var animatableData: CGFloat {
        get { topTrim }
        set { topTrim = newValue }
    }

    func inset(by amount: CGFloat) -> Self {
        var result = self
        result.insetAmount += amount
        return result
    }

    func path(in bounds: CGRect) -> Path {
        if unframed { return Path(bounds) }
        let box = bounds.divided(atDistance: topTrim, from: .minYEdge).remainder
            .insetBy(dx: insetAmount, dy: insetAmount)
        let resting = RoundedRectangle(cornerRadius: max(0, 16 - insetAmount), style: .continuous)
        guard !fullscreen, let layout, let reveal = layout.reveal, let edge = layout.edge,
              reveal.fraction > 0, reveal.fraction < 1, !box.isEmpty else { return resting.path(in: box) }
        let rail = layout.localCompact
        let sideways = edge == .left || edge == .right
        let length = sideways ? box.width : box.height
        let breadth = sideways ? box.height : box.width
        let seam = min(length, (sideways ? rail.width : rail.height) - insetAmount)
        guard length - seam > 0.5, seam > 2 else { return resting.path(in: box) }

        let low = max(0, sideways ? rail.minY : rail.minX)
        let high = min(breadth, sideways ? rail.maxY : rail.maxX)
        let source = reveal.source ?? CGRect(origin: .zero, size: rail.size).insetBy(
            dx: max(0, (rail.width - 28) / 2), dy: max(0, (rail.height - 28) / 2))
        let p = reveal.fraction
        let spread = p * p * (3 - 2 * p)
        let backLow = low * (1 - spread)
        let backHigh = high + (breadth - high) * spread
        let frontLow = min(breadth, max(0, low + (sideways ? source.minY : source.minX))) * (1 - spread)
        let frontHigh = breadth - (breadth - min(breadth, max(0, low + (sideways ? source.maxY : source.maxX)))) * (1 - spread)

        var vertices = [CGPoint(x: 0, y: backLow)]
        if abs(frontLow - backLow) > 0.25 {
            vertices += [CGPoint(x: seam, y: backLow), CGPoint(x: seam, y: frontLow)]
        }
        vertices += [CGPoint(x: length, y: frontLow), CGPoint(x: length, y: frontHigh)]
        if abs(frontHigh - backHigh) > 0.25 {
            vertices += [CGPoint(x: seam, y: frontHigh), CGPoint(x: seam, y: backHigh)]
        }
        vertices.append(CGPoint(x: 0, y: backHigh))

        var path = Path()
        path.move(to: CGPoint(x: 0, y: (backHigh + backLow) / 2))
        for index in vertices.indices {
            let current = vertices[index]
            let previous = vertices[(index + vertices.count - 1) % vertices.count]
            let next = vertices[(index + 1) % vertices.count]
            if current.x == seam {
                if previous.x != seam {
                    let end = vertices[(index + 2) % vertices.count]
                    let direction: CGFloat = end.x > previous.x ? 1 : -1
                    let width = 16 + min(10, (length - seam) / 2)
                    let before = min(width, abs(current.x - previous.x) / 2)
                    let after = min(width, abs(end.x - next.x) / 2)
                    let delta = next.y - current.y
                    let bend = min(abs(delta) / 2, width)
                    let rise = delta < 0 ? -bend : bend
                    let tangent = min(before, after) * 0.36 * (1 - bend / width)
                    let first = CGPoint(x: seam - direction * before, y: current.y)
                    let last = CGPoint(x: seam + direction * after, y: next.y)
                    path.addLine(to: first)
                    path.addCurve(to: CGPoint(x: seam, y: current.y + rise),
                                  control1: CGPoint(x: first.x + direction * before * 0.55, y: first.y),
                                  control2: CGPoint(x: seam - direction * tangent, y: current.y + rise * 0.45))
                    path.addLine(to: CGPoint(x: seam, y: next.y - rise))
                    path.addCurve(to: last,
                                  control1: CGPoint(x: seam + direction * tangent, y: next.y - rise * 0.45),
                                  control2: CGPoint(x: last.x - direction * after * 0.55, y: last.y))
                }
            } else {
                let radius = min(16 - insetAmount, hypot(previous.x - current.x, previous.y - current.y) / 2,
                                 hypot(next.x - current.x, next.y - current.y) / 2)
                path.addArc(tangent1End: current, tangent2End: next, radius: max(0, radius))
            }
        }
        path.closeSubpath()
        let transform: CGAffineTransform
        switch edge {
        case .right: transform = CGAffineTransform(translationX: box.minX, y: box.minY)
        case .left: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: box.maxX, ty: box.minY)
        case .below: transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: box.minX, ty: box.minY)
        case .above: transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: box.minX, ty: box.maxY)
        }
        return path.applying(transform)
    }
}

struct ContentView: View {
    @Environment(\.colorScheme) private var systemScheme
    @ObservedObject var model: AppModel
    @State private var cardTitle = CardTitleState()
    private var scheme: ColorScheme { model.settings.appearance.scheme ?? systemScheme }
    private var playerFrame: NSRect { NSRect(origin: .zero, size: model.shellLayout.frame.size) }
    private var content: NSRect { model.sourceIsFullscreen ? playerFrame : model.shellLayout.localContent }
    private var viewport: NSRect { model.sourceIsFullscreen ? playerFrame : model.shellLayout.localVisibleContent }
    private var compact: NSRect { model.shellLayout.localCompact }
    private var unframed: Bool { model.docked && !model.compactRailTucked && !model.sourceIsFullscreen }
    private var folding: Bool { model.shellLayout.foldingCard != nil && !model.sourceIsFullscreen }
    private var detailOutline: ShellOutline {
        let hideTitle = model.usesCardTitle && !cardTitle.visible && !model.taskShelfVisible &&
            !folding && model.shellLayout.reveal == nil
        return ShellOutline(unframed: !unframed, topTrim: hideTitle ? AttachedCardSize.title : 0)
    }
    private var stripOpacity: Double {
        min(1, compact.width / max(1, model.fullCompactSize.width), compact.height / max(1, model.fullCompactSize.height))
    }
    private var outline: ShellOutline {
        let trim = model.compactRailTucked && model.usesCardTitle && !cardTitle.visible &&
            !model.taskShelfVisible && !folding && model.shellLayout.reveal == nil
        return ShellOutline(layout: model.shellLayout, fullscreen: model.sourceIsFullscreen,
                            unframed: unframed, topTrim: trim ? 30 : 0)
    }
    private var detailOpacity: Double {
        if folding {
            let progress = model.shellLayout.reveal.map { 1 - $0.fraction } ?? stripOpacity
            return 1 - progress * progress * progress * progress
        }
        guard let reveal = model.shellLayout.reveal, !model.sourceIsFullscreen else { return 1 }
        let t = min(1, max(0, (reveal.fraction - 0.17) / 0.60))
        return t * t * (3 - 2 * t)
    }
    private var verticalRail: Bool { model.shellLayout.edge == .left || model.shellLayout.edge == .right }
    var body: some View {
        ZStack(alignment: .topLeading) {
            if !unframed && !model.sourceIsFullscreen && model.shellLayout.edge != nil && !compact.isEmpty {
                Rectangle().fill(.primary.opacity(0.025 * stripOpacity))
                    .allowsHitTesting(false)
                    .frame(
                        width: verticalRail
                            ? compact.width : model.shellLayout.frame.width,
                        height: verticalRail
                            ? model.shellLayout.frame.height : compact.height
                    )
                    .offset(
                        x: verticalRail ? compact.minX : 0,
                        y: verticalRail ? 0 : compact.minY)
            }
            DetailContentView(model: model, cardTitle: cardTitle)
                .background(CardModifierTracker(bars: model.floatingWindows.titleBars, state: $cardTitle))
                .background {
                    if !model.collapsed, !model.taskShelfVisible, model.visibleHandoff == nil, let task = model.selectedSideTask {
                        ProjectSurface(model:model, id:task.id)
                    }
                }
                .frame(
                    width: content.width > 0 ? content.width : model.preferredWebSize.width,
                    height: content.height > 0
                        ? max(1, content.height - (model.feedback == nil || model.sourceIsFullscreen ? 0 : model.feedbackSize.height))
                        : model.preferredWebSize.height
                )
                .overlay {
                    if !model.collapsed, !model.taskShelfVisible, !model.sourceIsFullscreen,
                       let id = model.selectedSideTask?.id {
                        CardUpdatePulse(model: model, id: id, outline: ShellOutline(topTrim: outline.topTrim)).id(id)
                    }
                }
                .scaleEffect(folding ? CalmMotion.cardScale(from: content.size, into: viewport.size) : 1)
                .calmOpacity(folding || (!model.collapsed && !model.taskShelfVisible) ? 1 : 0,
                             reduced: model.motionReduced || folding)
                .opacity(detailOpacity)
                .offset(x: folding ? (viewport.width - content.width) / 2 : content.minX - viewport.minX,
                        y: folding ? (viewport.height - content.height) / 2 : content.minY - viewport.minY)
                .frame(width: viewport.width, height: viewport.height, alignment: .topLeading)
                .clipShape(detailOutline)
                .offset(x: viewport.minX, y: viewport.minY)
                .allowsHitTesting(!model.collapsed && !model.taskShelfVisible)
                .accessibilityHidden(model.collapsed || model.taskShelfVisible)
            if model.taskShelfVisible && !model.sourceIsFullscreen {
                CalmTaskShelf(model: model, hasToolbar: !model.compactRailTucked)
                    .frame(width: content.width, height: content.height)
                    .opacity(detailOpacity)
                    .offset(x: content.minX - viewport.minX, y: content.minY - viewport.minY)
                    .frame(width: viewport.width, height: viewport.height, alignment: .topLeading)
                    .clipped().offset(x: viewport.minX, y: viewport.minY)
            }
            if !model.sourceIsFullscreen, let feedback = model.feedback, content.width > 0, !model.taskShelfVisible {
                RequestFeedbackView(model: model, feedback: feedback)
                    .id(feedback.id)
                    .opacity(detailOpacity)
                    .frame(width: content.width, height: min(model.feedbackSize.height, content.height))
                    .offset(x: content.minX, y: content.maxY - min(model.feedbackSize.height, content.height))
            }
            if model.usesCardTitle, !model.taskShelfVisible, !folding, model.shellLayout.reveal == nil,
               let id = model.selectedSideTask?.id, !content.isEmpty {
                AttachedCardResizeArea(model: model, id: id, visible: cardTitle.visible)
                    .id(id)
                    .frame(width: content.width, height: content.height)
                    .offset(x: content.minX, y: content.minY)
            }
            if !compact.isEmpty && !model.sourceIsFullscreen {
                Group {
                    if model.docked {
                        EdgeStrip(model: model, layout: model.edgeStrip)
                    } else {
                        CalmStrip(model: model)
                    }
                }
                    .frame(width: compact.width, height: compact.height, alignment: model.shellLayout.edge == nil ? .bottomTrailing : .topLeading)
                    .clipped().opacity(stripOpacity)
                    .allowsHitTesting(!model.compactRailTucked).accessibilityHidden(model.compactRailTucked)
                    .offset(x: compact.minX, y: compact.minY)
            }
        }
        .frame(width: model.shellLayout.frame.width, height: model.shellLayout.frame.height, alignment: .topLeading)
        .background(alignment: .topLeading) {
            if unframed {
                if !viewport.isEmpty {
                    shellMaterial.overlay { WindowDragArea() }
                        .frame(width: viewport.width, height: viewport.height)
                        .clipShape(detailOutline)
                        .offset(x: viewport.minX, y: viewport.minY)
                }
            } else {
                shellMaterial.overlay { WindowDragArea() }
            }
        }
        .overlay {
            if !unframed {
                ZStack {
                    outline.strokeBorder(scheme == .dark ? Color.white.opacity(0.13) : Color.white.opacity(0.9), lineWidth: 1)
                    outline.strokeBorder(model.accent.opacity(0.12), lineWidth: 0.5)
                }
                .calmOpacity(model.stackDimmed && !model.ambientTasks.isEmpty ? 0 : 1, reduced: model.motionReduced)
                .allowsHitTesting(false)
            }
        }
        .clipShape(outline)
        .contentShape(outline)
        .environment(\.calmReducedMotion, model.motionReduced)
        .environment(\.colorScheme, scheme)
        .preferredColorScheme(model.settings.appearance.scheme)
        .onChange(of: model.compactSize) { _, _ in model.onResize?(model.windowSize) }
        .onChange(of: model.visibleWindowPlayer.map(ObjectIdentifier.init)) { _, _ in
            if !model.sourceIsFullscreen { model.activeWindowPlayer?.exit() }
        }
        .onHover { model.pointerChanged($0) }
    }

    private var shellMaterial: some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
            LinearGradient(
                colors: scheme == .dark
                    ? [
                        Color(red: 0.14, green: 0.135, blue: 0.18).opacity(0.94),
                        Color(red: 0.10, green: 0.095, blue: 0.14).opacity(0.94),
                    ]
                    : [
                        Color(red: 0.98, green: 0.975, blue: 1).opacity(0.92),
                        Color(red: 0.93, green: 0.925, blue: 0.965).opacity(0.9),
                    ], startPoint: .topLeading, endPoint: .bottomTrailing)
            LinearGradient(colors: [model.accent.opacity(0.055), .clear], startPoint: .topTrailing, endPoint: .bottomLeading)
        }
    }
}

private extension AppModel {
    var usesCardTitle: Bool {
        !collapsed && selectedSideTask != nil && !showingWeb && visibleHandoff == nil && !sourceIsFullscreen
    }
}

struct DetailContentView: View {
    @ObservedObject var model: AppModel
    var cardTitle = CardTitleState(visible: true)
    @State private var usageVisible = false
    @State private var showingExitHint = false

    var pinnedTasksAction: CardCommands.Action? {
        guard model.compactRailTucked, !model.taskShelfVisible else { return nil }
        return CardCommands.Action(id: model.userText("活动窗口", "Active Windows")) { model.taskShelfVisible = true }
    }

    private var toolbarHeight: CGFloat { model.hasWebAddressBar ? 52 : 30 }
    private var toolbarVisible: Bool { model.usesCardTitle ? cardTitle.visible : model.detailControlsVisible }
    private var reservedHeight: CGFloat {
        model.usesCardTitle || (model.detailControlsVisible && !model.floatingSourceControls) ? toolbarHeight : 0
    }
    var body: some View {
        ZStack(alignment: .top) {
            interactionCard
            sourceHosts
            if usageVisible, !model.collapsed, !model.showingWeb, model.visibleHandoff == nil,
               let usage = model.selectedSideTask?.taskSurface?.markup.usage {
                CardUsageOverlay(text: usage, visible: $usageVisible).padding(.top, toolbarHeight)
            }
            toolbar
                .background {
                    if model.floatingSourceControls {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(.regularMaterial)
                            .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.10)) }
                            .shadow(color: .black.opacity(0.13), radius: 5, y: 2)
                    }
                }
                .padding(.horizontal, model.floatingSourceControls ? 4 : 0)
                .padding(.top, model.floatingSourceControls ? 3 : 0)
                .accessibilityElement(children: toolbarVisible ? .contain : .ignore)
                .modifier(RevealingControls(visible: toolbarVisible,
                                            height: toolbarHeight + (model.floatingSourceControls ? 3 : 0),
                                            reduced: model.motionReduced))
            if model.sourceIsFullscreen {
                Button { model.activeWindowPlayer?.exit() } label: {
                    Label("Exit fullscreen", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 11).frame(height: 28)
                        .foregroundStyle(.white)
                        .background(Color(red: 0.13, green: 0.13, blue: 0.16).opacity(0.92), in: Capsule())
                        .overlay { Capsule().strokeBorder(.white.opacity(0.20)) }
                        .shadow(color: .black.opacity(0.14), radius: 4, y: 1)
                }
                .buttonStyle(WindowDragButtonStyle(allowsWindowDrag: false))
                .accessibilityIdentifier("exit-window-player").help("Exit fullscreen (Esc)")
                .padding(.top, 7)
                .modifier(RevealingControls(visible: model.pointerNearSourceControls || showingExitHint,
                                           height: 40, reduced: model.motionReduced))
            }
        }
        .onContinuousHover { phase in
            switch phase {
            case let .active(point):
                model.trackSourcePointer(y: point.y)
            case .ended:
                model.trackSourcePointer(y: nil)
            }
        }
        .task(id: model.sourceIsFullscreen) {
            showingExitHint = model.sourceIsFullscreen
            if showingExitHint {
                do { try await Task.sleep(for: .milliseconds(1400)); showingExitHint = false }
                catch {}
            }
        }
        .preferredColorScheme(model.settings.appearance.scheme)
        .onChange(of: model.selectedSideTask?.id) { _, _ in usageVisible = false }
        .onChange(of: model.collapsed) { _, collapsed in if collapsed { usageVisible = false } }
        .onExitCommand {
            if usageVisible { usageVisible = false }
            else if model.sourceIsFullscreen { model.activeWindowPlayer?.exit() }
            else { model.collapse() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in model.refreshDailyJournals() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in model.refreshDailyJournals() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in model.refreshDailyJournals() }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            model.menuTracking = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            model.menuTracking = false
        }
    }
    private var toolbar: some View {
        let showing = model.showingWeb || model.visibleHandoff != nil
        let pin = CardCommands.Action(id: model.pinned ? model.userText("取消固定", "Unpin card") :
            model.userText("保持展开", "Keep open")) { model.pinned.toggle() }
        let controls = model.selectedSideTask.map {
            CardCommands(model: model, id: $0.id, pinAction: pin, usageVisible: showing ? nil : $usageVisible)
        }
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                if let task = model.selectedSideTask {
                    CardCornerButton(model: model, task: task, floating: false, modifier: cardTitle.modifier)
                } else {
                    Button { model.collapse() } label: {
                        Image(systemName: "chevron.down").font(.system(size: 10)).frame(width: 24, height: 26)
                    }
                    .buttonStyle(.plain).help(model.userText("折叠", "Collapse")).accessibilityLabel(model.userText("折叠", "Collapse"))
                }
                Text(toolbarTitle)
                .allowsHitTesting(false)
                .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                if let task = model.selectedSideTask, let edit = model.cardEditStatus(task.id) {
                    CardEditFeedback(model: model, status: edit)
                } else if let task = model.selectedSideTask, let activity = model.taskActivity(task),
                    activity.statusSymbol != nil || activity == .stale,
                    activity != .succeeded || task.taskSurface?.hasEditableOperation != true {
                    if activity.statusSymbol != nil { TaskActivityGlyph(model: model, task: task) }
                    Text(activity.label).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)

                if let card = model.selectedSideTask, let controls {
                    if !model.collapsed {
                        CardQuickActions(model: model, owner: model.capsuleOwner(card.id), floating: false,
                                         pinned: model.pinned, pin: pin, revealed: cardTitle.shortcuts)
                        CardChatButton(model: model, id: card.id)
                    }
                    CardMoreMenu(model: model, task: card, controls: controls, showingCard: !showing) {
                        if let tasks = pinnedTasksAction { Button(tasks.id, action: tasks.perform) }
                        if card.kind == .web || model.visibleHandoff != nil || model.libraryHasOriginal(card.id) {
                            Button(showing ? model.userText("显示卡片", "Show card") : model.userText("打开原件", "Show source")) {
                                if showing {
                                    model.setContentPreference(card.id, source: false)
                                    model.selectTask(card.id, expanded: true, preferSource: false)
                                } else { model.openTaskFromDoubleClick(card.id) }
                            }
                        }
                    }.id(card.id)
                } else if model.compactRailTucked && !model.taskShelfVisible {
                    PinnedTasksButton(model: model)
                }
            }.padding(.horizontal, 10).frame(height: 30).background {
                WindowDragArea(
                    cardCommands: controls,
                    onDoubleClick: model.selectedSideTask.map { task in
                        { model.openTaskFromDoubleClick(task.id) }
                    })
            }
            if model.hasWebAddressBar {
                SourceNavigationBar(model: model)
                    .id(model.visibleWindowPlayer.map(ObjectIdentifier.init))
            }
        }
    }

    private var toolbarTitle: String {
        if model.visibleHandoff?.isBrowserManager == true { return "Browser extensions" }
        guard let task = model.selectedSideTask else { return "Ferrila" }
        if task.kind == .timer { return "Timer" }
        return model.usesMusicCard(task) ? "Music" : task.title
    }

    var interactionCard: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: reservedHeight).allowsHitTesting(false)
            if let source = model.visibleHandoff {
                HandoffSourceView(source: source).id(ObjectIdentifier(source))
            } else if model.showingWeb {
                Spacer(minLength: 0)
            } else if let task = model.selectedSideTask {
                ExpandedTaskCard(model: model, task: task).id(task.id)
            } else {
                Button {
                    model.selectChat(true)
                } label: {
                    HStack {
                        Image(systemName: "sparkle").foregroundStyle(model.accent)
                        Text("A little help, when you need it.")
                        Spacer()
                        Text(model.settings.shortcut.title).foregroundStyle(.tertiary)
                    }
                    .font(.system(size: 11)).padding(12)
                }.buttonStyle(.plain)
            }
        }
    }
    var sourceHosts: some View {
        GeometryReader { geometry in
            let top = reservedHeight
            let side: CGFloat = top > 0 ? 3 : 0
            let bottom: CGFloat = top > 0 ? 4 : 0
            ZStack {
                ForEach(model.liveBrowsers.filter { !model.detachedIDs.contains($0.id) }, id: \.id) { browser in
                    Group {
                        if let page = browser.systemPage {
                            BrowserPageSurface(page: page, visible: model.visibleHandoff == nil && model.showingWeb && model.selectedSideTask?.id == browser.id)
                        } else { BrowserSurface(browser: browser) }
                    }
                        .frame(width: max(1, geometry.size.width - 2 * side), height: max(1, geometry.size.height - top - bottom))
                        .opacity(model.visibleHandoff == nil && model.showingWeb && model.selectedSideTask?.id == browser.id ? 1 : 0)
                        .allowsHitTesting(model.visibleHandoff == nil && model.showingWeb && model.selectedSideTask?.id == browser.id)
                        .accessibilityHidden(model.visibleHandoff != nil || !model.showingWeb || model.selectedSideTask?.id != browser.id)
                }
            }
            .padding(.leading, side)
            .padding(.top, top)
        }
    }

}

private struct RevealingControls: ViewModifier {
    let visible: Bool
    let height: CGFloat
    let reduced: Bool

    func body(content: Content) -> some View {
        content
            .frame(height: height, alignment: .top)
            .calmOpacity(visible ? 1 : 0, reduced: reduced)
            .frame(height: visible ? height : 0, alignment: .top)
            .clipped()
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}

enum CommandBarLayout {
    static let keyPromptHeight: Double = 42
    static let width: CGFloat = 480
    static let inputHeight: CGFloat = 54
    static let editorHeight: CGFloat = 24

    static func draftHeight(_ draft: String, continuing: Bool, lineWidth: CGFloat) -> CGFloat {
        guard !draft.isEmpty else { return editorHeight }
        let font = NSFont.systemFont(ofSize: continuing ? 14 : 19)
        let text = String(draft.prefix(1024)) + (draft.last?.isNewline == true ? " " : "")
        let size = (text as NSString).boundingRect(with: CGSize(width: lineWidth, height: 160),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return min(120, max(editorHeight, ceil(size.height) + 1))
    }
    static let rowHeight: CGFloat = 32
    static let listInset: CGFloat = 5
}

private struct CommandLens: View {
    var body: some View {
        let stroke = StrokeStyle(lineWidth: 1.8, lineCap: .round)
        ZStack {
            Path { path in
                path.move(to: CGPoint(x: 13.2, y: 13.2))
                path.addLine(to: CGPoint(x: 18.6, y: 18.6))
            }.stroke(style: stroke)
            Circle().stroke(style: stroke).frame(width: 13.5, height: 13.5).offset(x: -2, y: -2)
        }
        .foregroundStyle(.secondary)
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
    }
}

struct CommandWindowView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var systemScheme
    private var scheme: ColorScheme { model.settings.appearance.scheme ?? systemScheme }
    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let extra = max(0, size.height - CommandBarLayout.inputHeight)
            let radius = min(27 - min(5, extra / 6), size.height / 2, size.width / 2)
            let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
            CommandPanelView(model: model)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .background {
                    Rectangle().fill(.regularMaterial)
                        .overlay(CalmVisualStyle.windowFill(scheme).opacity(scheme == .dark ? 0.66 : 0.58))
                }
                .clipShape(outline)
                .overlay(outline.strokeBorder(.primary.opacity(scheme == .dark ? 0.16 : 0.11), lineWidth: 0.5))
        }
        .environment(\.calmReducedMotion, model.motionReduced)
        .environment(\.colorScheme, scheme)
        .preferredColorScheme(model.settings.appearance.scheme)
    }
}

struct CommandPanelView: View {
    @ObservedObject var model: AppModel
    private struct HistoryDeletion {
        enum Action {
            case clearChats([UUID: Set<UUID>])
            case trashTask(UUID,String)
            case purge([UUID: Date])
        }
        let title: String
        let detail: String
        let button: String
        let action: Action
    }
    @State private var deletion: HistoryDeletion?
    @State private var hoveredSuggestion: String?

    private var continuing: Bool {
        (model.dialogue == nil || model.commandThinking) && model.conversationHistoryVisible && model.conversationTaskID != nil
    }

    private func label(_ chinese: String, _ english: String) -> String {
        model.settings.commandBarLanguage.text(chinese, english)
    }

    private var commandMenu: some View {
        Menu {
            Button(label("添加附件…", "Attach files…")) { model.attachWorkFiles(to: model.commandAttachmentTarget, composer: true) }
            if let hint = model.inlineCommandSuggestion {
                let preview = hint.count > 24 ? String(hint.prefix(24)) + "…" : hint
                Button(label("删除建议「\(preview)」", "Delete suggestion “\(preview)”")) {
                    model.deleteCommandSuggestion(hint)
                }
            }
            Divider()
            Button(label("设置…", "Settings…")) { model.onSettings?() }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 16, weight: .medium))
                .frame(width: 24, height: 28).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(.secondary)
        .foregroundStyle(.secondary).help(label("指令选项", "Command options")).accessibilityLabel(label("指令选项", "Command options"))
    }

    private var composer: some View {
        VStack(spacing: 0) {
            DraftAttachments(model: model)
            composerInput
        }
        .acceptsFileDrop(model, target: model.commandAttachmentTarget, composer:true)
        .onChange(of: model.commandAttachmentTarget) { _, _ in model.inspectedDraftAttachment = nil }
    }

    private var composerInput: some View {
        let height = CommandBarLayout.draftHeight(model.command, continuing: continuing, lineWidth: model.composerTextWidth)
        return HStack(spacing: 10) {
            if model.voiceInput.active {
                DictationIndicator(voice: model.voiceInput, chinese: model.settings.commandBarLanguage.usesChinese()).frame(width: 20)
            } else if model.barMode == .newTask {
                Text(label("新任务", "New task"))
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(model.accent).fixedSize()
                    .accessibilityIdentifier("bar-new-task")
                Divider().frame(height: 18)
            } else if !continuing {
                CommandLens().frame(width: 20, height: 20)
                 .help(label("按住 " + model.settings.shortcut.title + " 听写", "Hold " + model.settings.shortcut.title + " to dictate"))
            }
            CommandEditor(model: model, continuing: continuing).frame(maxWidth: .infinity).frame(height: height)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    guard width > 0 else { return }
                    let bounds = NSRect(x: 0, y: 0, width: width, height: height)
                    let usable = (model.composerField?.cell?.titleRect(forBounds: bounds).width ?? width) - 4
                    if usable > 0, model.composerTextWidth != usable { model.composerTextWidth = usable }
                }
                .allowsHitTesting(!model.commandThinking)
            HStack(spacing: 10) {
                if model.commandThinking { waitingControls }
                else { composerControls }
            }
            .frame(minWidth: model.command.isEmpty ? 0 : 72, alignment: .trailing)
        }.buttonStyle(.plain).padding(.leading, continuing ? 12 : 17).padding(.trailing, continuing ? 12 : 13)
        .frame(height: (continuing ? 39 : CommandBarLayout.inputHeight) + height - CommandBarLayout.editorHeight)
        .background {
            if continuing { RoundedRectangle(cornerRadius: 11).fill(.primary.opacity(0.035)) }
        }
    }

    private var waitingControls: some View {
        Button { model.cancelDialogue() } label: {
            Image(systemName: "xmark").font(.system(size: 13, weight: .medium))
                .frame(width: 24, height: 28).contentShape(Rectangle())
        }
        .accessibilityLabel(label("取消", "Cancel"))
        .accessibilityIdentifier("cancel-command-thinking")
        .help(label("取消", "Cancel"))
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var composerControls: some View {
        if let owner = model.conversationTaskID, let run = model.runOwning(owner), !run.stopping {
            Button {
                guard model.conversationTaskID == owner, model.runOwning(owner) === run else { return }
                model.cancelUserActivity(run.runID)
            } label: {
                Image(systemName: "stop.circle").font(.system(size: 18))
            }.help(label("停止当前请求", "Stop current request"))
                .accessibilityIdentifier("stop-conversation-request")
        }
        if continuing {
            Button { model.attachWorkFiles(to: model.commandAttachmentTarget, composer: true) } label: {
                Image(systemName: "paperclip").font(.system(size: 15))
            }.help(label("添加附件", "Attach files")).accessibilityLabel(label("添加附件", "Attach files"))
        }
        if !model.voiceInput.active && model.selectedCommandSuggestion == nil && (continuing || !model.command.isEmpty) {
            Button(action: send) {
                Image(systemName: "return").font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary).frame(width: 24, height: 26).contentShape(Rectangle())
            }
            .accessibilityLabel(label("发送", "Send"))
            .disabled(model.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help(label("发送（⌥↩ 新建任务）", "Send (⌥↩ starts a new task)"))
        }
        let drafts = model.predictionEngine.recoveries
        let alternatives = model.availableConversationDrafts
        if (!drafts.isEmpty || !alternatives.isEmpty) && model.selectedCommandSuggestion == nil {
            Menu {
                ForEach(alternatives) { draft in
                    Button { model.recoverConversationDraft(draft.id) } label: {
                        Text(verbatim: String(draft.text.prefix(48)))
                    }
                }
                ForEach(drafts) { draft in
                    Button {
                        model.predictionEngine.recover(draft.id)
                    } label: {
                        Text(verbatim: draft.preview + "  ·  " + draft.date.formatted(date: .omitted, time: .shortened))
                    }
                }
            } label: {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 15))
                    .frame(width: 24, height: 28).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(.secondary)
            .foregroundStyle(.secondary).help(label("恢复草稿和原内容", "Restore draft with original context"))
            .accessibilityLabel(label("恢复草稿", "Restore draft")).accessibilityIdentifier("restore-draft")
        }
        if model.barContext.needsAccessibility && model.command.isEmpty && model.canSuggestCommands {
            Button(label("允许读取选区…", "Enable selection access…")) {
                Task {
                    await model.selectionPermission.request(in: model)
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            .help(label("在系统设置的辅助功能中允许 Ferrila", "Allow Ferrila in System Settings → Accessibility"))
        }
        if !continuing {
            if model.dialogue == nil || (model.dialogue?.choices.isEmpty == true && model.compactConversation != nil) {
                let owner = model.compactConversation?.id
                let title = owner == nil ? label("对话历史", "Chat history") : label("打开对话", "Open chat")
                Button {
                    if let owner { model.openTaskConversation(owner) }
                    else { model.openTaskHistory() }
                } label: {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 15, weight: .regular))
                        .frame(width: 24, height: 28).contentShape(Rectangle())
                }
                .foregroundStyle(.secondary).help(title).accessibilityLabel(title)
                .accessibilityIdentifier("bar-chat")
            }
            commandMenu
        }
    }

    private var suggestions: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.45)
            VStack(spacing: 0) {
                ForEach(model.commandSuggestionRows, id: \.element) { index, suggestion in
                    let selected = model.selectedCommandSuggestion == index
                    let hovered = hoveredSuggestion == suggestion
                    let highlighted = selected || (model.selectedCommandSuggestion == nil && hovered)
                    HStack(spacing: 0) {
                        Button {
                            model.acceptCommandSuggestion(at: index, submit: false)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.up.left").font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.tertiary).frame(width: 20)
                                Text(verbatim: suggestion).lineLimit(1).truncationMode(.tail)
                                    .foregroundStyle(highlighted ? .primary : .secondary)
                                Spacer(minLength: 0)
                                Image(systemName: "return").font(.system(size: 11)).foregroundStyle(.secondary)
                                    .calmOpacity(selected ? 1 : 0, reduced: model.motionReduced).accessibilityHidden(true)
                            }
                            .padding(.leading, 11).frame(height: CommandBarLayout.rowHeight)
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel(suggestion)
                        Button {
                            hoveredSuggestion = nil
                            model.deleteCommandSuggestion(suggestion)
                        } label: {
                            Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 34, height: CommandBarLayout.rowHeight)
                                .contentShape(Rectangle())
                        }
                        .calmOpacity(hovered || selected ? 1 : 0, reduced: model.motionReduced)
                        .allowsHitTesting(hovered || selected).accessibilityHidden(!hovered && !selected)
                        .help(label("删除建议", "Delete suggestion"))
                        .accessibilityLabel(label("删除建议", "Delete suggestion") + " " + suggestion)
                        .accessibilityIdentifier("delete-command-suggestion-\(index)")
                    }
                    .buttonStyle(CalmButtonStyle())
                    .background {
                        RoundedRectangle(cornerRadius: 8).fill(.primary)
                            .calmOpacity(highlighted ? 0.07 : 0, reduced: model.motionReduced)
                    }
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { hoveredSuggestion = suggestion; model.predictionEngine.freezeSuggestions() }
                        else if hoveredSuggestion == suggestion { hoveredSuggestion = nil }
                    }
                }
            }
            .font(.system(size: 14)).padding(.horizontal, 6).padding(.vertical, CommandBarLayout.listInset)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onDisappear { hoveredSuggestion = nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let deletion {
                VStack(alignment: .leading, spacing: 12) {
                    Text(deletion.title).font(.system(size: 16, weight: .semibold, design: .rounded)).lineLimit(3)
                    Text(deletion.detail)
                        .font(.system(size: 13)).lineSpacing(3).foregroundStyle(.secondary)
                    HStack {
                        Spacer()
                        Button(label("取消", "Cancel")) { self.deletion = nil }
                            .accessibilityIdentifier("cancel-history-deletion")
                        Button(deletion.button, role: .destructive) {
                            self.deletion = nil
                            switch deletion.action {
                            case .clearChats(let chats): model.clearHistoryChats(chats)
                            case .trashTask(let id,let scope): Task {
                                guard model.trashReview([id]).scope == scope else { return }
                                if InstalledProject.ids.contains(id) { await model.trashLibraryCards([id]) }
                                else { await model.moveCardsToTrash([id]) }
                            }
                            case .purge(let entries): model.permanentlyDelete(entries)
                            }
                        }
                        .disabled(!canConfirm(deletion))
                        .accessibilityIdentifier("confirm-history-deletion")
                    }
                }
                .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                panelContents
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background { WindowDragArea() }
        .preferredColorScheme(model.settings.appearance.scheme).tint(model.accent)
        .onChange(of: model.commandWindowHeight) { _, height in
            if model.commandPanelVisible { model.onCommandResize?(height) }
        }
        .onChange(of: model.commandFocusRequest) { _, _ in deletion = nil }
        .onExitCommand {
            if deletion != nil { deletion = nil }
            else if model.showingTrash { model.showingTrash = false }
            else if model.commandThinking { model.cancelDialogue() }
            else { model.discardCommandPanel() }
        }
    }

    @ViewBuilder private var panelContents: some View {
        if model.dialogue == nil && model.conversationHistoryVisible && !continuing {
            HStack {
                if model.showingTrash {
                    Button { model.showingTrash = false } label: {
                        Image(systemName: "chevron.left").frame(width: 24, height: 28)
                    }.accessibilityLabel(label("任务历史", "Task history")).accessibilityIdentifier("back-to-history")
                }
                Text(model.showingTrash ? label("回收站", "Trash") : label("任务历史", "Task history"))
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                Spacer()
                if !model.showingTrash {
                    Button(label("回收站", "Trash")) { model.showingTrash = true }
                        .font(.system(size: 13)).foregroundStyle(.secondary).accessibilityIdentifier("open-task-trash")
                    Button { model.openNewTask() } label: {
                        Image(systemName: "plus").frame(width: 28, height: 28)
                    }.help(label("新建任务", "New task")).accessibilityLabel(label("新建任务", "New task")).accessibilityIdentifier("history-new-task")
                }
            }.buttonStyle(.plain).padding(.horizontal, 20).frame(height: 62)
            Divider().opacity(0.3)
        } else if !continuing {
            if let context = model.compactConversation {
                ConversationHeading(title:context.title, bound:context.bound, language:model.settings.commandBarLanguage)
                    .padding(.horizontal, 20).padding(.top, 8).frame(height: 30)
            }
            composer
        }
        if model.showModelKeyPrompt {
            HStack(spacing: 8) {
                Image(systemName: "key")
                Text(model.mainServiceState == "checking"
                    ? label("正在验证 API Key…", "Verifying your API key…")
                    : label("请先验证 API Key", "Verify your API key to continue."))
                Spacer()
                Button(label("去设置", "Open Settings")) { model.openModelSettings() }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .accessibilityIdentifier("command-open-model-settings")
            }
            .font(.system(size: 13)).foregroundStyle(.secondary)
            .padding(.horizontal, 20).padding(.bottom, 8).frame(height: CommandBarLayout.keyPromptHeight)
        }
        if let dialogue = model.dialogue, !model.commandThinking {
            DialoguePanel(model: model, dialogue: dialogue)
        } else if !model.commandThinking || continuing {
            commandDetails
        }
    }

    @ViewBuilder private var commandDetails: some View {
        if !model.showModelKeyPrompt && model.conversationTaskID != nil && model.mainServiceState == "checking" {
            HStack(spacing: 8) {
                if !model.commandThinking {
                    ProgressView().controlSize(.small)
                    Text(label("正在检查模型连接…", "Checking model connection…"))
                }
                Spacer()
            }
            .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 20).frame(height: 32)
        }
        if let error = model.lastActionError {
            Text(error).font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 20).padding(
                .vertical, 6)
        }
        if model.conversationHistoryVisible {
            Group {
                if model.showingTrash {
                    TaskTrashView(model: model) { requestPurge([$0]) }
                } else {
                    TaskConversationHistoryView(model: model) { item in requestDeletion(item) }
                }
            }.frame(maxHeight: model.historyContentHeight)
                .disabled(model.commandThinking)
                .allowsHitTesting(!model.commandThinking)
            if continuing {
                composer.padding(.horizontal, 14).padding(.vertical, 6)
            }
        } else if let consent = model.selectionConsent {
            VStack(alignment: .leading, spacing: 7) {
                Text(verbatim: consent.preview).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Text(label("将这 \(consent.count) 个字符发送至 \(consent.recipient)？",
                           "Send \(consent.count) characters to \(consent.recipient)?"))
                    .font(.system(size: 12)).lineLimit(2).truncationMode(.middle).help(consent.recipient)
                HStack(spacing: 8) {
                    Spacer()
                    Button(label("取消", "Cancel")) { model.selectionConsent = nil }
                    if model.predictionEngine.selectionAvailable && consent.origin != nil && model.pendingSource?.selection != nil {
                        Button(label("始终允许", "Always allow")) {
                            model.sendCommand(confirming: consent, remember: true)
                        }
                        .accessibilityIdentifier("always-allow-selection")
                        .help(label("仅对此服务生效，可在设置中撤销。", "Only for this service. Revoke in Settings → Data."))
                    }
                    Button(label("允许一次", "Allow once")) { model.sendCommand(confirming: consent) }
                        .buttonStyle(.borderedProminent)
                }.font(.system(size: 12)).controlSize(.small)
            }.padding(.horizontal, 18).frame(height: AppModel.SelectionConsent.height)
        } else if model.showsCommandList {
            suggestions
                .allowsHitTesting(!model.updatingSuggestions)
                .accessibilityHidden(model.updatingSuggestions)
                .calmOpacity(model.updatingSuggestions ? 0.44 : 1, reduced: model.motionReduced)
                .transition(.opacity)
        }
        if model.conversationHistoryVisible { historyFooter.disabled(model.commandThinking) }
    }

    private var historyFooter: some View {
        HStack {
            Text(model.settings.shortcut.title + label(" · 按住听写", " · hold to dictate")).foregroundStyle(.tertiary).overlay {
                WindowDragArea()
            }
            Spacer()
            if model.showingTrash {
                Button(label("清空回收站…", "Empty Trash…")) { requestPurge(model.trashedTasks) }
                    .disabled(model.trashedTasks.isEmpty).accessibilityIdentifier("empty-task-trash")
            } else if let id = model.conversationTaskID {
                Button {
                    if let item = model.taskHistoryItems.first(where: { $0.id == id }) {
                        requestDeletion(item)
                    }
                } label: {
                    Image(systemName: model.isFavoriteCard(id) ? "lock.fill" : "trash").frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .disabled(model.isFavoriteCard(id))
                .help(model.isFavoriteCard(id) ? model.favoriteProtectionHint : model.deleteTaskLabel)
                .accessibilityLabel(model.isFavoriteCard(id) ? model.favoriteProtectionHint : model.deleteTaskLabel)
                .accessibilityIdentifier("delete-history-tasks")
            } else {
                Button(label("清空聊天记录…", "Clear All Chats…")) {
                    let chats = model.historyChatSelection
                    guard !chats.isEmpty else { return }
                    deletion = HistoryDeletion(title: label("清空所有聊天记录？", "Clear all chats?"),
                        detail: label("卡片及其数据会保留。聊天记录清空后无法恢复。", "Cards and their data will be kept. Cleared chats can’t be recovered."),
                        button: label("清空聊天记录", "Clear Chats"), action: .clearChats(chats))
                }
                .disabled(!model.canClearChatMessages || model.messages.isEmpty)
                .accessibilityIdentifier("clear-history-chats")
            }
            Button {
                model.onSettings?()
            } label: {
                Image(systemName: "gearshape")
            }.help(label("设置", "Settings"))
            Button {
                model.discardCommandPanel()
            } label: {
                Text("esc").padding(.horizontal, 5).padding(.vertical, 2).background(
                    .primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
            }.help(label("返回工作区", "Return to your work"))
        }.font(.system(size: 10)).buttonStyle(.plain).padding(.horizontal, 20).padding(.bottom, 12)
    }

    private func canConfirm(_ deletion: HistoryDeletion) -> Bool {
        if case .clearChats = deletion.action { return model.canClearChatMessages }
        if case .trashTask(let id,let scope) = deletion.action {
            return model.permitsCardDeletion([id]) && model.trashReview([id]).scope == scope
        }
        return true
    }
    private func requestDeletion(_ item: TaskHistoryItem) {
        guard model.permitsCardDeletion([item.id]) else { return }
        let review = model.trashReview([item.id])
        if review.policy(model.preferences) == .direct {
            Task {
                guard model.trashReview([item.id]).scope == review.scope else { return }
                await model.moveCardsToTrash([item.id])
            }
            return
        }
        let permanent = InstalledProject.ids.contains(item.id)
        deletion = HistoryDeletion(title: permanent ? label("删除预制卡片“" + item.title + "”？","Delete built-in card “" + item.title + "”?")
            : label("将“" + item.title + "”移入回收站？", "Move “" + item.title + "” to Trash?"),
            detail: model.trashWarning([item.id]),
            button: permanent ? label("删除","Delete") : label("移入回收站", "Move to Trash"), action: .trashTask(item.id,review.scope))
    }
    private func requestPurge(_ items: [TrashedTask]) {
        guard let first = items.first else { return }
        let title = items.count == 1 ? label("永久删除“" + first.title + "”？", "Permanently delete “" + first.title + "”?")
            : label("永久删除这 \(items.count) 个任务？", "Permanently delete these \(items.count) tasks?")
        deletion = HistoryDeletion(title: title,
            detail: label("将永久删除所选任务、对话和专属附件。此操作无法撤销。", "The selected tasks, conversations and their attachments will be permanently deleted. This cannot be undone."),
            button: label("永久删除", "Delete Permanently"),
            action: .purge(Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.date) })))
    }
    func send() {
        guard !model.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.sendCommand()
    }
}

extension ThemeTone {
    var hex: String {
        switch self {
        case .iris: return "#a49bdf"
        case .mint: return "#7cc4ac"
        case .peach: return "#efa878"
        case .sky: return "#75bdec"
        case .rose: return "#e391ae"
        case .stone: return "#b0b8c7"
        }
    }
}
