import SwiftUI
import WebKit

struct CardUpdatePulse: View {
    @ObservedObject var model: AppModel
    let id: UUID
    let outline: ShellOutline
    @Environment(\.colorScheme) private var scheme
    @State private var motion = CalmMotionDriver()
    @State private var strength = 0.0

    var body: some View {
        let receipt = model.taskActivityReceipts[id]
        let tint = CalmVisualStyle.tint(model.accent, scheme: scheme)
        ZStack {
            outline.strokeBorder(tint.opacity(0.10), lineWidth: 6)
            outline.strokeBorder(tint.opacity(0.75), lineWidth: 2)
        }
        .opacity(strength)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        // Only a new, confirmed edit of the mounted card earns a pulse.
        .onChange(of: receipt?.id) { _, _ in
            motion.cancel()
            strength = 0
            guard receipt?.edit == true, receipt?.activity == .succeeded, !model.motionReduced else { return }
            motion.run(duration: 1.1) { [binding = $strength] t in
                binding.wrappedValue = min(1, 16 * t) * (1 - t)
            }
        }
        .onDisappear { motion.cancel(); strength = 0 }
    }
}

struct CardEditFeedback: View {
    @ObservedObject var model: AppModel
    let status: CardEditStatus
    @Environment(\.colorScheme) private var scheme
    @State private var showProgress = false

    var body: some View {
        let pending = status == .editing || status == .checking
        HStack(spacing:0) {
            if !pending || showProgress { feedback }
        }
        .animation(CalmMotion.response(reduced: model.motionReduced), value: showProgress)
        .allowsHitTesting(false)
        .task(id:pending) {
            showProgress = false
            guard pending else { return }
            do { try await Task.sleep(for:.milliseconds(500)) } catch { return }
            showProgress = true
        }
    }

    private var feedback: some View {
        let accent = CalmVisualStyle.tint(model.accent, scheme: scheme)
        let label = status.label(model)
        return HStack(spacing: 5) {
            if let symbol = status.symbol {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
            } else {
                ProgressLights(tint: accent, reduced: model.motionReduced)
            }
            if status != .updated {
                Text(label).font(.system(size: 11, weight: .medium)).lineLimit(1)
            }
        }
        .foregroundStyle(status == .failed ? Color.primary : accent)
        .fixedSize()
        .help(label).accessibilityElement(children: .ignore).accessibilityLabel(label)
        .accessibilityIdentifier("card-edit-status")
        .transition(.opacity)
    }
}

struct CardChatButton: View {
    let model: AppModel
    let id: UUID

    var body: some View {
        let label = model.userText("打开对话", "Open chat")
        Button {
            model.openTaskConversation(model.capsuleOwner(id))
        } label: {
            Image(systemName: "bubble.left")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 23, height: 23).contentShape(Rectangle())
        }
        .buttonStyle(CalmButtonStyle()).help(label).accessibilityLabel(label)
        .accessibilityIdentifier("card-open-chat")
    }
}

// Present help inside the existing window. Its content size never participates
// in measuring the document and the web view stays mounted underneath.
struct CardUsageOverlay: View {
    let text: String
    @Binding var visible: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.calmReducedMotion) private var reduced
    @State private var appeared = false

    var body: some View {
        let copy = Text(verbatim: text).font(.system(size: 13)).lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 380, alignment: .leading)
            .accessibilityIdentifier("card-usage-text")
        ViewThatFits(in: .vertical) {
            copy
            ScrollView { copy }
        }
        .opacity(appeared || reduced ? 1 : 0)
        .offset(y: appeared || reduced ? 0 : 3)
        .animation(CalmMotion.response(reduced: reduced), value: appeared)
        .padding(.horizontal, 18).padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(CalmVisualStyle.windowFill(scheme))
        .contentShape(Rectangle())
        .onTapGesture { visible = false }
        .accessibilityAction(.escape) { visible = false }
        .onAppear { appeared = true }
        .onDisappear { visible = false }
        .transition(.identity)
    }
}

struct FloatingTaskCard: View {
    @ObservedObject var model: AppModel
    let id: UUID
    @State var pinned: Bool
    var minimumSize = NSSize.zero
    @State private var title = CardTitleState()
    @State private var sourceError: String?
    @State private var handoff: HandoffSource?
    @State private var usageVisible = false
    @Environment(\.colorScheme) private var systemScheme

    private var scheme: ColorScheme { model.settings.appearance.scheme ?? systemScheme }
    private var browser: BrowserController? { model.liveBrowsers.first { $0.id == id } }

    private func label(_ zh: String, _ en: String) -> String {
        model.settings.commandBarLanguage.text(zh, en)
    }

    var body: some View {
        let folding = model.pendingCardTrash[id]?.presentation == .floating && model.pendingCardTrash[id]?.phase == .arriving
        // Trim only the painted window. Moving the WebKit viewport on hover
        // would change responsive output and feed a new size into the panel.
        let outline = ShellOutline(topTrim: title.visible || folding ? 0 : 34)
        GeometryReader { space in
            if let task = model.sideTasks.first(where: { $0.id == id }) {
                let size = model.floatingWindows.foldingSize(for: id) ?? space.size
                VStack(spacing: 0) {
                    titlebar(task)
                        .calmOpacity(title.visible ? 1 : 0, reduced: model.motionReduced)
                        .allowsHitTesting(title.visible)
                        .accessibilityHidden(!title.visible)
                    if let handoff {
                        HandoffSourceView(source: handoff).id(ObjectIdentifier(handoff))
                    } else {
                        ZStack {
                            if !task.opensSourceByDefault {
                                ExpandedTaskCard(model: model, task: task, container: .window { openOriginal(task) })
                                    .id(task.id)
                            }
                            if task.kind == .web { web(task) }
                        }
                        .task(id: task.opensSourceByDefault) {
                            guard task.opensSourceByDefault,
                                  browser == nil || model.dormantLaunchSession?.taskID == id else { return }
                            do { try await model.beginTaskSourceRestore(task).value }
                            catch is CancellationError {}
                            catch {
                                guard !Task.isCancelled else { return }
                                sourceError = error.localizedDescription
                                model.setContentPreference(id, source: false, learn: false)
                            }
                        }
                        .overlay {
                            if usageVisible, !task.opensSourceByDefault, let usage = task.taskSurface?.markup.usage {
                                CardUsageOverlay(text: usage, visible: $usageVisible)
                                    .onExitCommand { usageVisible = false }
                            }
                        }
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .top)
                .overlay { CardUpdatePulse(model: model, id: id, outline: outline) }
                .background {
                    if handoff == nil { ProjectSurface(model:model, id:id) }
                }
                .scaleEffect(CalmMotion.cardScale(from: size, into: space.size))
                .frame(width: space.size.width, height: space.size.height)
            }
        }
        .background { WindowDragArea() }
        .background {
            Rectangle().fill(.regularMaterial)
                .overlay {
                    LinearGradient(colors: scheme == .dark
                        ? [Color(red: 0.14, green: 0.135, blue: 0.18).opacity(0.94), Color(red: 0.10, green: 0.095, blue: 0.14).opacity(0.94)]
                        : [Color(red: 0.98, green: 0.975, blue: 1).opacity(0.92), Color(red: 0.93, green: 0.925, blue: 0.965).opacity(0.9)],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                }
        }
        .animation(CalmMotion.response(reduced: model.motionReduced || folding)) { content in
            content.overlay { outline.strokeBorder(scheme == .dark ? .white.opacity(0.13) : .white.opacity(0.9), lineWidth: 1).allowsHitTesting(false) }
                .clipShape(outline)
        }
        .frame(minWidth: folding ? 1 : minimumSize.width, minHeight: folding ? 1 : minimumSize.height)
        .environment(\.calmReducedMotion, model.motionReduced)
        .environment(\.colorScheme, scheme)
        .preferredColorScheme(model.settings.appearance.scheme)
        .background(CardModifierTracker(bars: model.floatingWindows.titleBars, state: $title))
        .onDisappear { handoff?.close() }
    }

    private var pinAction: CardCommands.Action {
        CardCommands.Action(id: pinned ? label("取消置顶", "Unpin") : label("置顶", "Pin")) {
            pinned.toggle()
            model.floatingWindows.setPinned(pinned, for: id)
        }
    }

    private func titlebar(_ task: SideTask) -> some View {
        let edit = model.cardEditStatus(id)
        let showing = task.opensSourceByDefault || handoff != nil
        let controls = CardCommands(model: model, id: id, pinAction: pinAction, usageVisible: showing ? nil : $usageVisible)
        return HStack(spacing: 4) {
            CardCornerButton(model: model, task: task, floating: true, modifier: title.modifier)
            if task.kind != .timer && (!model.usesMusicCard(task) || task.opensSourceByDefault) {
                Text(task.title)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .lineLimit(1).truncationMode(.tail).allowsHitTesting(false)
            }
            Spacer(minLength: 4)
            if let edit { CardEditFeedback(model: model, status: edit).padding(.trailing, 6) }
            CardQuickActions(model: model, owner: model.capsuleOwner(id), floating: true,
                             pinned: pinned, pin: pinAction, revealed: title.shortcuts)
            CardChatButton(model: model, id: id)
            CardMoreMenu(model: model, task: task, controls: controls, showingCard: !showing) {
                if task.kind == .web || hasOriginal(task) {
                    Button(showing ? label("显示卡片", "Show card") : label("打开原件", "Show source")) {
                        if let handoff { handoff.close(); self.handoff = nil }
                        else if showing { model.setContentPreference(id, source: false) }
                        else { openOriginal(task) }
                    }
                }
            }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9).frame(height: 34)
        .background {
            WindowDragArea(cardCommands: controls)
        }
        .alert(label("原件不可用", "Source unavailable"),
            isPresented: Binding(get: { sourceError != nil }, set: { if !$0 { sourceError = nil } })) {
            Button(label("好", "OK")) { sourceError = nil }
        } message: { Text(sourceError ?? "") }
    }


    @ViewBuilder private func web(_ task: SideTask) -> some View {
        let visible = task.opensSourceByDefault
        if let browser {
            VStack(spacing: 3) {
                if visible { SourceNavigationBar(model: model, taskBrowser: browser) }
                if let page = browser.systemPage { BrowserPageSurface(page: page, visible: visible) }
                else { BrowserSurface(browser: browser) }
            }
            .id(ObjectIdentifier(browser))
            .padding(.horizontal, 4).padding(.bottom, 4)
            .opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible)
        } else if visible {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func hasOriginal(_ task: SideTask) -> Bool {
        task.reading?.references?.first != nil || task.workFile != nil || (task.taskSurface?.apiData?.recordPagePointer != nil && task.liveValues?["recordPageURL"] != nil)
    }

    private func openOriginal(_ task: SideTask) {
        if task.kind == .web {
            model.floatingWindows.noteInteraction(id)
            model.setContentPreference(id, source: true)
            return
        }
        guard handoff == nil else { return }
        do {
            let url: URL
            if let file = task.workFile { url = try file.existingURL() }
            else if let citation = task.reading?.references?.first { url = try PublicDataClient.url(citation.url) }
            else if let raw = task.liveValues?["recordPageURL"] { url = try PublicDataClient.url(raw) }
            else { return }
            handoff = try HandoffSource(taskID: id, destination: url, model: model)
        } catch { sourceError = error.localizedDescription }
    }
}

enum CardContainer {
    case sideScreen
    case window(openOriginal: () -> Void)

    var isWindow: Bool {
        if case .window = self { return true }
        return false
    }
}

struct ExpandedTaskCard: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    var container: CardContainer = .sideScreen

    var body: some View {
        content.taskAttachments(model, task: task)
    }

    @ViewBuilder private var content: some View {
        if task.reading != nil {
            ReadingCardView(model: model, task: task)
        } else if let label = task.terminalLabel, ![.timer, .calendar].contains(task.kind) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text(label).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button { model.closeTask(task.id) } label: {
                        Image(systemName: "checkmark").frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Acknowledge and close " + task.title)
                }.padding(16)
                Spacer(minLength: 0)
            }
        } else if task.attachmentCollection == true {
            AttachmentCollectionView(model: model, id: task.id)
        } else if task.scratchpad != nil {
            ScratchpadCard(model: model, id: task.id)
        } else if model.usesMusicCard(task) {
            scrollable { size in MusicCard(model: model, task: task, windowSize: size) }
        } else if task.kind == .timer {
            scrollable { size in
                TimerCard(model: model, windowSize: size, windowID: container.isWindow ? task.id : nil)
            }
        } else {
            CardDocument(model: model, task: task, container: container)
        }
    }

    @ViewBuilder private func scrollable<Content: View>(@ViewBuilder _ build: @escaping (CGSize?) -> Content) -> some View {
        if !container.isWindow && !model.hasManualCardSize(task.id) {
            build(nil)
        } else {
            GeometryReader { space in
                ScrollView { build(space.size).frame(minHeight: space.size.height, alignment: .top) }
            }
        }
    }
}

struct CardDocumentHost: NSViewRepresentable {
    let document: CardDocument
    @Environment(\.calmReducedMotion) private var reducedMotion

    @MainActor final class Page {
        enum Content {
            case program(CardProgram, CardAppView.Coordinator)
            case html(WKWebView, HTMLCardView.Coordinator)
        }

        let id: UUID
        let view = NSView()
        let content: Content
        weak var windows: FloatingTaskWindows?

        init(_ document: CardDocument) {
            id = document.task.id
            windows = document.model.floatingWindows
            if let program = document.program {
                let coordinator = CardAppView.Coordinator()
                content = .program(program, coordinator)
                document.app.mount(view, coordinator: coordinator)
            } else {
                let card = document.html
                let coordinator = card.makeCoordinator()
                let web = card.makeView(coordinator)
                web.autoresizingMask = [.width, .height]
                view.addSubview(web)
                content = .html(web, coordinator)
            }
        }

        var program: CardProgram? {
            if case let .program(program, _) = content { return program }
            return nil
        }

        func invalidate() {
            switch content {
            case .program(_, let coordinator): coordinator.session.invalidate()
            case .html(let web, let coordinator): HTMLCardView.dismantleNSView(web, coordinator: coordinator)
            }
        }
    }

    func makeCoordinator() -> Page {
        let windows = document.model.floatingWindows
        if let page = windows.takeDocument(document.task.id) {
            if page.program == document.program { return page }
            page.invalidate()
        }
        let page = Page(document)
        windows.documents.add(page)
        return page
    }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        let view = context.coordinator.view
        view.autoresizingMask = [.width, .height]
        view.frame = container.bounds
        container.addSubview(view)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        let page = context.coordinator
        guard page.view.superview === container else { return }
        switch page.content {
        case .program(_, let coordinator):
            coordinator.session.reduceMotion = reducedMotion || document.model.motionReduced
            document.app.update(page.view, coordinator: coordinator)
        case .html(let web, let coordinator): document.html.update(web, coordinator)
        }
    }

    static func dismantleNSView(_ container: NSView, coordinator page: Page) {
        guard page.view.superview === container, page.windows?.movingDocuments[page.id] !== page else { return }
        if let windows = page.windows { windows.foldOrInvalidate(page) }
        else { page.invalidate() }
    }
}

struct CardDocument: View {
    let model: AppModel
    let task: SideTask
    let container: CardContainer
    @State private var inputActive = false

    var program: CardProgram? { task.taskSurface?.markup.program }

    var body: some View {
        WebRendererContent { CardDocumentHost(document: self).id(program) }
            .onDisappear { interaction(false) }
    }

    var app: CardAppView {
        CardAppView(model: model, task: task, interaction: interaction)
    }

    var html: HTMLCardView {
        HTMLCardView(markup: task.presentation, compact: false, state: model.expandedCardState(task),
            allowedActions: task.allowedActions, imageURLs: model.cardImageURLs(task),
            collectFields: task.kind == .workspace, measuresContent: !container.isWindow || task.kind == .workspace,
            project: (model, task.id), mediaActions: task.mediaActions,
            appearance: model.settings.appearance, accent: model.settings.theme.hex, reduceMotion: model.motionReduced,
            action: action, interaction: interaction, contentLayout: { height, width in
                guard container.isWindow == model.detachedIDs.contains(task.id) else { return }
                if container.isWindow { model.floatingWindows.fitDocument(task.id, height: height, requiredWidth: width) }
                else { model.fitCardSurface(task.id, height: height) }
            })
    }

    private func interaction(_ active: Bool) {
        guard active != inputActive, !active || !container.isWindow else { return }
        inputActive = active
        model.controlInteraction(active)
    }

    private func action(_ name: String, _ value: String?) {
        if case .window(let openOriginal) = container {
            switch name {
            case "source": openOriginal(); return
            case "dismiss": model.foldLibraryCard(task.id); return
            case "expand": model.floatingWindows.focus(task.id); return
            default: break
            }
        }
        model.cardAction(task.id, action: name, value: value)
    }
}
