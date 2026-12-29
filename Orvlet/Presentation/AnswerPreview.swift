import SwiftUI

struct AnswerPreview {
    struct Entry {
        let id: UUID
        let display: PresentationDisplay?
    }

    enum Page: Equatable {
        case compact, conversations, answer(UUID, fromList: Bool)
    }

    var entries: [Entry] = []
    var page: Page = .compact
    var dismissed = false
    var expandedDisplay: PresentationDisplay?
    var display: PresentationDisplay? {
        page == .compact ? entries.last?.display : expandedDisplay
    }
}

extension AppModel {
    var answerPreviewRows: [(message: ChatMessage, title: String)] {
        guard !answerPreview.entries.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        let titles = conversationTitles(taskHistoryItems)
        var seen = Set<UUID>()
        return answerPreview.entries.reversed().compactMap { entry in
            guard let message = byID[entry.id], let owner = message.taskID, let title = titles[owner],
                  seen.insert(owner).inserted else { return nil }
            return (message, title)
        }
    }

    func settleAnswerComposer() {
        if commandPanelVisible && !conversationHistoryVisible {
            selectChat(false, restoreFocus: false)
            return
        }
        // The caller owns this submission. Detach it before clearing the editor.
        commandParked = false
        dialogueTurns = []
        dialogue = nil
        command = ""
        if barMode == .newTask { barMode = .automatic }
    }

    func presentAnswer(_ id: UUID, owner: UUID, display: PresentationDisplay?) {
        unreadReplyIDs.insert(id)
        guard !showingTranscript(owner), !answerPreview.entries.contains(where: { $0.id == id }) else { return }
        if answerPreview.dismissed { answerPreview = AnswerPreview() }
        answerPreview.entries.append(.init(id: id, display: display))
        onAnswerPreviewChanged?()
    }

    func showAnswerPreviewPage(_ page: AnswerPreview.Page) {
        var preview = answerPreview
        if case .answer(let id, _) = page {
            guard preview.entries.contains(where: { $0.id == id }) else { return }
            unreadReplyIDs.remove(id)
        }
        if preview.page == .compact { preview.expandedDisplay = preview.display }
        preview.page = page
        answerPreview = preview
        onAnswerPreviewChanged?()
    }

    func closeShownAnswer() {
        switch answerPreview.page {
        case .compact:
            if let id = answerPreviewRows.first?.message.id { closeAnswer(id) }
        case .answer(let id, _): closeAnswer(id)
        case .conversations: dismissAnswerPreview()
        }
    }

    // A newer answer can arrive between rendering the button and handling its click.
    func closeAnswer(_ id: UUID, read: Bool = false) {
        guard let owner = messages.first(where: { $0.id == id })?.taskID,
              let end = answerPreview.entries.firstIndex(where: { $0.id == id }) else { return }
        if read { unreadReplyIDs.remove(id) }
        let earlier = Set(answerPreview.entries[...end].map(\.id))
        let removed = Set(messages.filter { $0.taskID == owner && earlier.contains($0.id) }.map(\.id))
        var preview = answerPreview
        preview.entries.removeAll { removed.contains($0.id) }
        if preview.entries.isEmpty { dismissAnswerPreview(); return }
        preview.page = .compact
        preview.expandedDisplay = nil
        answerPreview = preview
        onAnswerPreviewChanged?()
    }

    func dismissAnswerPreview() {
        guard !answerPreview.entries.isEmpty else { return }
        if let onAnswerPreviewChanged {
            answerPreview.dismissed = true
            onAnswerPreviewChanged()
        } else { answerPreview = AnswerPreview() }
    }

    func pruneAnswerPreview() {
        guard !answerPreview.entries.isEmpty else { return }
        let ids = Set(messages.map(\.id))
        var preview = answerPreview
        preview.entries.removeAll { !ids.contains($0.id) }
        guard preview.entries.count != answerPreview.entries.count else { return }
        if preview.entries.isEmpty { preview = AnswerPreview() }
        else if case .answer(let id, _) = preview.page, !ids.contains(id) { preview.page = .conversations }
        answerPreview = preview
        onAnswerPreviewChanged?()
    }

    func copyAnswer(_ id: UUID, to pasteboard: NSPasteboard = .general) -> Bool {
        guard let message = messages.first(where: { $0.id == id && !$0.isUser }) else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(message.text, forType: .string)
    }
}

@MainActor
final class AnswerPreviewWindow {
    unowned let model: AppModel
    private let pasteboard: NSPasteboard?
    private(set) var panel: NSPanel?
    private let motion = CalmMotionDriver()
    private var targetFrame: NSRect?

    init(model: AppModel, pasteboard: NSPasteboard? = nil) {
        self.model = model
        self.pasteboard = pasteboard
    }

    func owns(_ window: NSWindow?) -> Bool {
        guard let panel else { return false }
        return window === panel
    }

    static func placement(in visible: NSRect, height: CGFloat) -> NSRect {
        let area = visible.insetBy(dx: 16, dy: 16)
        let width = min(352, area.width)
        return NSRect(x: area.maxX - width, y: area.minY, width: width, height: min(height, area.height))
    }

    func update() {
        let rows = model.answerPreviewRows
        let count = rows.count
        guard count > 0, !model.answerPreview.dismissed else {
            guard let panel, panel.isVisible else {
                if model.answerPreview.dismissed { model.answerPreview = AnswerPreview() }
                return
            }
            guard targetFrame != nil else { return }
            targetFrame = nil
            panel.ignoresMouseEvents = true
            let opacity = panel.alphaValue
            motion.run(duration: model.motionReduced ? 0 : 0.16, window: panel, update: {
                panel.alphaValue = opacity * (1 - $0)
            }, completion: { [weak self] in
                panel.orderOut(nil)
                if let model = self?.model, model.answerPreview.dismissed { model.answerPreview = AnswerPreview() }
            })
            return
        }
        let captured = model.answerPreview.display
        let screen = captured.flatMap { display in
            NSScreen.screens.first { display.owns($0.frame) }
        }
        guard let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        let height: CGFloat
        switch model.answerPreview.page {
        case .compact:
            let width = max(1, Self.placement(in: visible, height: 0).width - 32)
            let body = String((rows.first?.message.text ?? "").prefix(800))
            let size = (body as NSString).boundingRect(with: NSSize(width: width, height: 100),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: 13)])
            height = 58 + min(94, max(23, ceil(size.height * 1.24))) + (count > 1 ? 38 : 0)
        case .conversations:
            height = min(330, 55 + CGFloat(count) * 48)
        case .answer(let id, _):
            let answer = model.messages.first { $0.id == id }?.text ?? ""
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 4
            let width = max(1, Self.placement(in: visible, height: 0).width - 32)
            let textHeight = (answer as NSString).boundingRect(with: NSSize(width: width, height: 330),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: 13), .paragraphStyle: paragraph]).height
            height = max(140, min(330, ceil(textHeight) + 119))
        }
        var frame = Self.placement(in: visible, height: height)
        #if DEBUG
        if model.isLiveTest { frame.origin = NSPoint(x: -18000, y: -18000) }
        #endif
        guard frame != targetFrame else { return }
        targetFrame = frame
        let window = panel ?? makePanel()
        let visibleAlready = window.isVisible
        let start = visibleAlready && window.frame.minX == frame.minX ? window.frame : frame.offsetBy(dx: 0, dy: -7)
        let opacity = visibleAlready ? window.alphaValue : 0
        window.ignoresMouseEvents = false
        window.setFrame(start, display: false)
        window.alphaValue = opacity
        if !visibleAlready {
            if model.isLiveTest { window.orderBack(nil) }
            else { window.orderFrontRegardless() }
        }
        let duration = visibleAlready
            ? (frame.height > start.height ? CalmMotion.expand : CalmMotion.collapse)
            : CalmMotion.content
        motion.run(duration: model.motionReduced ? 0 : duration, window: window) { progress in
            window.setFrame(CalmMotion.blend(start, frame, progress), display: true)
            window.alphaValue = opacity + (1 - opacity) * progress
        }
    }

    private func makePanel() -> NSPanel {
        let window = AnswerPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        window.title = model.userText("问答", "Answers")
        window.becomesKeyOnlyIfNeeded = true
        window.isFloatingPanel = true
        window.level = .floating
        window.hidesOnDeactivate = false
        window.isExcludedFromWindowsMenu = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        let hosting = AnswerHostingView(rootView: AnswerPreviewView(model: model, pasteboard: pasteboard))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
        panel = window
        #if FERRILA_TRACELAB
        model.traceLab.answerWindow = window
        #endif
        return window
    }
}

private final class AnswerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class AnswerHostingView: NSHostingView<AnswerPreviewView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct AnswerPreviewView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var scheme
    let pasteboard: NSPasteboard?

    private func copy(_ message: ChatMessage) {
        guard model.copyAnswer(message.id, to: pasteboard ?? .general) else { return }
        model.closeAnswer(message.id, read: true)
    }

    private func followUp(_ message: ChatMessage) {
        guard let owner = message.taskID else { return }
        model.openTaskConversation(owner, showing: message.id)
        model.closeAnswer(message.id, read: true)
    }

    private var fill: Color { CalmVisualStyle.windowFill(scheme) }
    private var ink: Color { CalmVisualStyle.tint(model.accent, scheme: scheme) }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 17, style: .continuous) }

    var body: some View {
        let rows = model.answerPreviewRows
        let page = model.answerPreview.page
        if let latest = rows.first {
            ZStack(alignment: .bottom) {
                if page == .compact && rows.count > 1 {
                    shape.fill(fill).overlay { shape.strokeBorder(ink.opacity(0.18)) }
                        .padding(.horizontal, 9)
                }
                Group {
                    switch page {
                    case .compact: compact(latest.message, title: latest.title, others: rows.count - 1)
                    case .conversations: conversations(rows)
                    case .answer(let id, let fromList):
                        if let message = model.messages.first(where: { $0.id == id }), let owner = message.taskID {
                            answer(message, title: model.titleForConversation(owner), fromList: fromList,
                                   unread: rows.contains { model.unreadReplyIDs.contains($0.message.id) })
                                .id(id)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(fill, in: shape)
                .clipShape(shape)
                .overlay { shape.strokeBorder(ink.opacity(0.17)).allowsHitTesting(false) }
                .padding(.bottom, page == .compact && rows.count > 1 ? 5 : 0)
            }
            .animation(CalmMotion.animation(reduced: model.motionReduced), value: page)
            .preferredColorScheme(model.settings.appearance.scheme)
        }
    }

    private func compact(_ message: ChatMessage, title: String, others: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button { model.showAnswerPreviewPage(.answer(message.id, fromList: false)) } label: {
                    HStack(spacing: 5) {
                        Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        Image(systemName: "chevron.up").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("answer-preview-latest")
                .help(model.userText("展开全文", "Expand answer"))
                icon("document.on.document", label: model.userText("复制回答", "Copy answer")) {
                    copy(message)
                }.accessibilityIdentifier("answer-preview-copy")
                icon("arrowshape.turn.up.left", label: model.userText("追问", "Follow up")) {
                    followUp(message)
                }.accessibilityIdentifier("answer-preview-open")
                closeButton
            }
            .padding(.leading, 16).padding(.trailing, 10).padding(.top, 8)
            Text(excerpt(message))
                .font(.system(size: 13)).lineSpacing(3).lineLimit(5).textSelection(.enabled)
                #if FERRILA_TRACELAB
                .background {
                    if let session = model.traceLab.session, message.text.count <= 800 {
                        TraceLabMessage(session: session, message: message.id, excerpt: excerpt(message))
                    }
                }
                #endif
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.top, 6)
            Spacer(minLength: 4)
            if others > 0 {
                Divider().opacity(0.45).padding(.horizontal, 14)
                Button { model.showAnswerPreviewPage(.conversations) } label: {
                    HStack {
                        Text(model.userText("另有 \(others) 个对话", "\(others) more"))
                        Spacer()
                        Image(systemName: "chevron.up").font(.system(size: 9, weight: .semibold))
                    }
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(ink)
                    .frame(height: 31).padding(.horizontal, 15).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("answer-preview-stack")
            }
        }
    }

    private func conversations(_ rows: [(message: ChatMessage, title: String)]) -> some View {
        VStack(spacing: 0) {
            header(model.userText("最近答复", "Recent answers"), back: .compact, symbol: "chevron.down")
            Divider().opacity(0.45).padding(.horizontal, 14)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows, id: \.message.id) { row in
                        let id = row.message.id
                        Button { model.showAnswerPreviewPage(.answer(id, fromList: true)) } label: {
                            HStack(spacing: 9) {
                                Circle().fill(model.unreadReplyIDs.contains(id) ? ink : .clear)
                                    .frame(width: 5, height: 5)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                    Text(excerpt(row.message)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 6)
                                Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 15).frame(height: 47).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("answer-preview-row-\(id)")
                        Divider().opacity(0.35).padding(.leading, 29).padding(.trailing, 14)
                    }
                }.padding(.vertical, 4)
            }
        }
    }

    private func answer(_ message: ChatMessage, title: String, fromList: Bool, unread: Bool) -> some View {
        VStack(spacing: 0) {
            header(title, back: fromList ? .conversations : .compact, symbol: fromList ? "chevron.left" : "chevron.down",
                   unread: unread)
            Divider().opacity(0.45).padding(.horizontal, 14)
            ScrollView {
                ConversationAnswerText(model: model, text: message.text, message: message)
                    .font(.system(size: 13)).lineSpacing(4).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .accessibilityIdentifier("answer-preview-body")
            }
            Divider().opacity(0.45).padding(.horizontal, 14)
            HStack {
                Button {
                    followUp(message)
                } label: {
                    Label(model.userText("打开对话", "Open chat"), systemImage: "arrow.up.right")
                }
                .accessibilityIdentifier("answer-preview-open")
                Spacer(minLength: 6)
                Button {
                    copy(message)
                } label: {
                    Label(model.userText("复制回答", "Copy answer"), systemImage: "document.on.document")
                }.accessibilityIdentifier("answer-preview-copy")
            }
            .buttonStyle(.borderless).font(.system(size: 11, weight: .medium))
            .foregroundStyle(ink).padding(.horizontal, 15).frame(height: 42)
        }
    }

    private func header(_ title: String, back: AnswerPreview.Page, symbol: String, unread: Bool = false) -> some View {
        HStack(spacing: 8) {
            icon(symbol, label: back == .compact ? model.userText("收起", "Collapse") : model.userText("最近答复", "Recent answers")) {
                model.showAnswerPreviewPage(back)
            }
            Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 6)
            if unread {
                Circle().fill(ink).frame(width: 5, height: 5)
                    .accessibilityLabel(model.userText("有未读答复", "Unread answers"))
                    .accessibilityIdentifier("answer-preview-unread")
            }
            closeButton
        }
        .padding(.horizontal, 12).frame(height: 44)
    }

    private var closeButton: some View {
        icon("xmark", label: model.userText("关闭", "Close")) {
            model.closeShownAnswer()
        }.accessibilityIdentifier("answer-preview-close")
    }

    private func icon(_ name: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary).frame(width: 24, height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }

    private func excerpt(_ message: ChatMessage) -> String {
        let text = ConversationAnswerText.attributed(String(message.text.prefix(800)), references: [])
        return String(text.characters)
    }
}
