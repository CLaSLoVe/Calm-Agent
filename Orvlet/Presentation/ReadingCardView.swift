import SwiftUI

struct ReadingCardView: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    private var draft: String {
        get { model.readingRequests.drafts[task.id] ?? "" }
        nonmutating set { model.readingRequests.drafts[task.id] = newValue.isEmpty ? nil : newValue }
    }
    @State private var copied = false

    private func label(_ zh: String, _ en: String) -> String {
        model.readingLanguage.text(zh, en)
    }

    var body: some View {
        if let current = model.sideTasks.first(where: { $0.id == task.id })?.reading {
            VStack(alignment: .leading, spacing: 0) {
                if current.phase == .needsSource {
                    Text(label("请粘贴要处理的原文，或选中 Ferrila 网页里的文字后重新提问。",
                               "Paste the source below, or select text on a Ferrila page and ask again."))
                        .font(.system(size: 14)).foregroundStyle(.secondary).lineSpacing(4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(16)
                } else if current.phase == .streaming && current.answer.isEmpty {
                    Text(verbatim: model.messages.last(where: { $0.id == current.messageID })?.text ?? current.prompt)
                        .font(.system(size: CGFloat(current.fontSize ?? 15))).foregroundStyle(.secondary)
                        .lineLimit(3).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(16)
                } else {
                    ReadingText(model: model, id: task.id, text: current.answer, fontSize: CGFloat(current.fontSize ?? 15))
                        .id(current.messageID).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if current.phase == .failed || current.phase == .stopped {
                    HStack(spacing: 10) {
                        Text(current.phase == .stopped ? label("已停止", "Stopped") : label("未能完成，请检查模型连接。", "Couldn’t finish. Check the model connection."))
                            .foregroundStyle(.secondary)
                        if model.readingRequests.retrySource(task.id) != nil {
                            Button(label("重试", "Retry")) { model.readingRequests.retry(task.id) }
                                .buttonStyle(.link).accessibilityIdentifier("reading-retry")
                        }
                    }.font(.system(size: 12)).padding(.horizontal, 16).padding(.bottom, 8)
                }
                Divider().opacity(0.45)
                HStack(spacing: 10) {
                    TextField(current.phase == .needsSource ? label("粘贴原文", "Paste text") : label("继续追问", "Ask a follow-up"),
                              text: Binding(get: { draft }, set: { draft = $0 }), axis: .vertical)
                        .font(.system(size: 14)).lineLimit(1...4).textFieldStyle(.plain)
                        .onSubmit { send() }
                        .accessibilityIdentifier("reading-draft")
                    if let selection = model.cardModelSelection(task.id) {
                        CardModelControl(model: model, id: task.id, selection: selection)
                    }
                    if current.phase == .complete && current.copyButton != false && !current.answer.isEmpty {
                        Button {
                            copied = model.copyReading(task.id)
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 24, height: 24)
                        }
                        .foregroundStyle(.secondary).help(label("复制结果", "Copy result"))
                        .accessibilityLabel(label("复制结果", "Copy result"))
                        .task(id: copied) {
                            if copied {
                                try? await Task.sleep(for: .seconds(1))
                                if !Task.isCancelled { copied = false }
                            }
                        }
                    }
                    if current.phase == .streaming {
                        Button { model.readingRequests.stop(task.id) } label: {
                            Image(systemName: "stop.circle").frame(width: 24, height: 24)
                        }.help(label("停止生成", "Stop generating")).accessibilityLabel(label("停止生成", "Stop generating"))
                    } else {
                        Button { send() } label: {
                            Image(systemName: "arrow.up.circle.fill").frame(width: 24, height: 24)
                        }.disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .help(label("发送", "Send")).accessibilityLabel(label("发送", "Send")).accessibilityIdentifier("reading-send")
                    }
                }
                .buttonStyle(.plain).font(.system(size: 18)).padding(.horizontal, 16).padding(.vertical, 10)
            }
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
    }

    private func send() {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              model.sideTasks.first(where: { $0.id == task.id })?.reading?.phase != .streaming else { return }
        model.recordPanelInteraction(task.id)
        guard !model.commandThinking else { model.resumeParkedCommand(focus: true); return }
        model.selectChat(true, conversation: task.id)
        guard model.conversationTaskID == task.id else { return }
        if !model.command.isEmpty { model.keepDraft(model.command, from: task.id, for: task.id) }
        model.command = draft
        model.sendCommand(fileInput: .independent)
        draft = ""
    }
}

extension AppModel {
    func copyReading(_ id: UUID, to clipboard: NSPasteboard = .general) -> Bool {
        guard let content = sideTasks.first(where: { $0.id == id })?.reading,
              content.phase == .complete, !content.answer.isEmpty else { return false }
        clipboard.clearContents()
        guard clipboard.setString(content.answer, forType: .string),
              clipboard.string(forType: .string) == content.answer else { return false }
        recordTaskEvent(id, "copied answer")
        return true
    }
}

private struct ReadingText: NSViewRepresentable {
    let model: AppModel
    let id: UUID
    let text: String
    let fontSize: CGFloat

    final class Reader: NSTextView, NSTextViewDelegate {
        var openCitation: ((URL) -> Void)?
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL else { return false }
            openCitation?(url)
            return true
        }
        var appliedSize: CGFloat = 0
        var copied: (() -> Void)?
        override func copy(_ sender: Any?) {
            super.copy(sender)
            if selectedRange().length > 0 { copied?() }
        }
    }

    final class Scroll: NSScrollView {
        var restored = false
        var offset: CGFloat = 0
        var moved: ((CGFloat) -> Void)?
        var interacted: (() -> Void)?
        override func layout() {
            super.layout()
            guard !restored, contentSize.height > 0, let reader = documentView as? Reader,
                  !reader.string.isEmpty else { return }
            if let container = reader.textContainer { reader.layoutManager?.ensureLayout(for: container) }
            restored = true
            if offset > 0 { contentView.scroll(to: CGPoint(x: 0, y: offset)) }
        }
        override func scrollWheel(with event: NSEvent) {
            super.scrollWheel(with: event)
            moved?(contentView.bounds.minY)
            if event.phase == .began || event.phase.isEmpty { interacted?() }
        }
    }

    func makeNSView(context: Context) -> Scroll {
        let scroll = Scroll()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let reader = Reader(frame: .zero)
        reader.drawsBackground = false
        reader.isEditable = false
        reader.isSelectable = true
        reader.isVerticallyResizable = true
        reader.isHorizontallyResizable = false
        reader.autoresizingMask = [.width]
        reader.textContainer?.widthTracksTextView = true
        reader.textContainerInset = NSSize(width: 12, height: 12)
        reader.setAccessibilityIdentifier("orvlet.reading.answer")
        reader.delegate = reader
        reader.openCitation = { [weak model, id] url in model?.openHandoff(url, taskID: id) }
        reader.copied = { [weak model, id] in model?.recordPanelInteraction(id) }
        scroll.offset = model.readingRequests.scrollOffsets[id] ?? 0
        scroll.moved = { [weak model, id] y in model?.readingRequests.scrollOffsets[id] = y }
        scroll.interacted = { [weak model, id] in model?.recordPanelInteraction(id) }
        scroll.documentView = reader
        return scroll
    }

    func updateNSView(_ scroll: Scroll, context: Context) {
        guard let reader = scroll.documentView as? Reader, reader.string != text || reader.appliedSize != fontSize else { return }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 5
        style.paragraphSpacing = 6
        let old = reader.string
        let append = reader.appliedSize == fontSize && text.hasPrefix(old)
        reader.appliedSize = fontSize
        let segment = append ? String(text.dropFirst(old.count)) : text
        let insertion = NSAttributedString(string: segment, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: style
        ])
        if append { reader.textStorage?.append(insertion) }
        else { reader.textStorage?.setAttributedString(insertion) }
        for citation in model.sideTasks.first(where: { $0.id == id })?.reading?.references ?? [] {
            guard let url = try? PublicDataClient.url(citation.url) else { continue }
            var start = text.startIndex
            while let range = text.range(of:citation.url, options:.literal, range:start..<text.endIndex) {
                reader.textStorage?.addAttribute(.link, value:url, range:NSRange(range,in:text))
                start = range.upperBound
            }
        }
        scroll.needsLayout = true
    }
}
