import SwiftUI
import QuartzCore

private func singleLineHint(_ text: String, fitting width: CGFloat, font: NSFont) -> String {
    let first = String(text.prefix { !$0.isNewline })
    let attributes: [NSAttributedString.Key: Any] = [.font: font]
    if first == text && (first as NSString).size(withAttributes: attributes).width <= width { return first }
    var visible = ""
    for character in first {
        let next = visible + String(character)
        if ((next + "…") as NSString).size(withAttributes: attributes).width > width { break }
        visible = next
    }
    return visible + "…"
}

private final class CompletionLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private let reveal = CalmMotionDriver()
    private var hint = ""
    private var ink = NSColor.clear

    func hide() {
        reveal.cancel()
        isHidden = true
    }

    func show(_ full: String, after draft: String, width: CGFloat, font: NSFont, color: NSColor, reduced: Bool) {
        let continuation = String(full.dropFirst(draft.count))
        let suffix = singleLineHint(continuation, fitting: width - 4, font: font)
        toolTip = suffix == continuation ? nil : full
        guard isHidden || hint != full || stringValue != suffix || self.font != font ||
                ink != color || (reduced && reveal.isRunning) else { return }
        let samePrediction = !isHidden && hint == full
        reveal.cancel()
        hint = full
        ink = color
        if self.font != font { self.font = font }
        isHidden = false
        let now = CACurrentMediaTime()
        let added = suffix.count
        if reduced || samePrediction || added == 0 {
            attributedStringValue = NSAttributedString(string: suffix, attributes: [.font: font, .foregroundColor: color])
            return
        }
        let stagger = min(0.012, 0.055 / Double(max(1, added - 1)))
        let starts = (0..<added).map { now + Double($0) * stagger }
        let fade = draft.isEmpty ? 0.165 : 0.115
        let value = NSMutableAttributedString(string: suffix, attributes: [.font: font, .foregroundColor: color])
        func paint(_ label: CompletionLabel, at time: CFTimeInterval) {
            var offset = 0
            for (letter, start) in zip(suffix, starts) {
                let length = letter.utf16.count
                let t = min(1, max(0, (time - start) / fade))
                let opacity = 1 - 0.78 * (1 - t) * (1 - t)
                value.addAttribute(.foregroundColor, value: color.withAlphaComponent(opacity),
                                   range: NSRange(location: offset, length: length))
                offset += length
            }
            label.attributedStringValue = value
        }
        paint(self, at: now)
        reveal.run(duration: fade + Double(added - 1) * stagger, window: window) { [weak self] progress in
            guard let self else { return }
            paint(self, at: progress == 1 ? .infinity : CACurrentMediaTime())
        }
    }
}

@MainActor
final class CommandTextField: NSTextField, NSTextFieldDelegate {
    weak var model: AppModel?
    private let completion = CompletionLabel(labelWithString: "")
    private var focusRequest = -1
    private var syncedDraft: String?

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = false
        lineBreakMode = .byWordWrapping
        cell?.isScrollable = false
        cell?.wraps = true
        delegate = self
        completion.setAccessibilityElement(false)
        completion.usesSingleLineMode = true
        completion.lineBreakMode = .byTruncatingTail
        setAccessibilityLabel(model.settings.commandBarLanguage.usesChinese() ? "指令" : "Command")
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { focusIfNeeded() }
        else { completion.hide(); completion.removeFromSuperview() }
    }

    func focusIfNeeded() {
        guard let model, let window, model.commandPanelVisible, isEditable, focusRequest != model.commandFocusRequest else { return }
        focusRequest = model.commandFocusRequest
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, self.isEditable, self.model?.commandPanelVisible == true else { return }
            if window.firstResponder !== self.currentEditor() || self.currentEditor() == nil {
                window.makeFirstResponder(self)
                (self.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: (self.stringValue as NSString).length, length: 0))
            }
            #if FERRILA_TRACELAB
            self.model?.traceLab.session?.observeCommand()
            #endif
            if let model = self.model, let range = model.restoredEditorSelection,
               let editor = self.currentEditor() as? NSTextView {
                model.restoredEditorSelection = nil
                if NSMaxRange(range) <= editor.string.utf16.count { editor.setSelectedRange(range) }
            }
        }
    }

    func sync(continuing: Bool) {
        guard let model else { return }
        model.composerField = self
        if !model.commandPanelVisible && window?.isVisible == true && window?.ignoresMouseEvents == true { return }
        let editable = !model.commandThinking
        if isEditable != editable {
            isEditable = editable
            currentEditor()?.isEditable = editable
            if !editable { focusRequest = -1 }
        }
        let size: CGFloat = continuing ? 14 : 19
        if font?.pointSize != size { font = .systemFont(ofSize: size) }
        let editor = currentEditor() as? NSTextView
        if editor?.hasMarkedText() != true && !model.composerMarked && syncedDraft != model.command {
            syncedDraft = model.command
            if let editor, editor.string != model.command {
                editor.string = model.command
                editor.setSelectedRange(NSRange(location: (model.command as NSString).length, length: 0))
            } else if editor == nil && stringValue != model.command { stringValue = model.command }
        }
        let chinese = model.settings.commandBarLanguage.usesChinese()
        let placeholder: String?
        switch model.voiceInput.phase {
        case .idle where model.dialogueHint != nil || model.retryHint != nil: placeholder = draftPlaceholder()
        case .idle where model.barMode == .newTask:
            placeholder = model.inlineCommandSuggestion == nil ? (chinese ? "输入要求…" : "What would you like to do?") : nil
        case .idle where model.dialogue != nil:
            placeholder = chinese ? "继续输入…" : "Continue…"
        case .idle:
            placeholder = model.inlineCommandSuggestion == nil ? (continuing
                ? (chinese ? "继续这项任务…" : "Continue this task…")
                : (chinese ? "问问 Ferrila…" : "Ask Ferrila…")) : nil
        case .preparing: placeholder = chinese ? "正在准备麦克风…" : "Preparing microphone…"
        case .listening: placeholder = chinese ? "正在听，松开即可转写" : "Listening… release to transcribe"
        case .transcribing: placeholder = chinese ? "正在转写…" : "Transcribing…"
        }
        if placeholderString != placeholder { placeholderString = placeholder }
        switch model.barMode {
        case .automatic: setAccessibilityLabel(chinese ? "指令" : "Command")
        case .newTask: setAccessibilityLabel(chinese ? "新任务" : "New task")
        case .reply: setAccessibilityLabel((chinese ? "回复 " : "Replying to ") + model.conversationTitle)
        }
        setAccessibilityHelp(chinese ? "按住 " + model.settings.shortcut.title + " 听写，按右方向键补全。" :
            "Hold " + model.settings.shortcut.title + " to dictate. Use the right arrow to accept a suggestion.")
        drawCompletion()
        focusIfNeeded()
    }

    private func draftPlaceholder() -> String? {
        guard let hint = model?.dialogueHint ?? model?.retryHint, let font, let cell else { return nil }
        return singleLineHint(hint, fitting: cell.titleRect(forBounds: bounds).width - 4, font: font)
    }

    fileprivate func drawCompletion() {
        if let saved = draftPlaceholder(), placeholderString != saved { placeholderString = saved }
        guard let model, isEditable, bounds.height <= CommandBarLayout.editorHeight, model.retryHint == nil, let hint = model.inlineCommandSuggestion,
            let editor = currentEditor() as? NSTextView,
            !editor.hasMarkedText(), editor.string == model.command, editor.selectedRange() == NSRange(location: (editor.string as NSString).length, length: 0),
            let containerView = superview as? CommandEditorContainer, let font, let cell else {
            completion.hide()
            return
        }
        let dark = model.settings.appearance.scheme.map { $0 == .dark }
            ?? (effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        let title = cell.titleRect(forBounds: bounds)
        let prefix = (model.command as NSString).size(withAttributes: [.font: font]).width
        let x = title.minX + prefix + 2
        let available = title.maxX - x
        guard available > 2 else { completion.hide(); return }
        if completion.superview !== containerView { containerView.addSubview(completion, positioned: .above, relativeTo: nil) }
        completion.show(hint, after: model.command, width: available, font: font, color: NSColor(white: dark ? 0.64 : 0.49, alpha: 1),
                        reduced: model.motionReduced)
        let rect = NSRect(x: x, y: title.minY, width: available, height: completion.intrinsicContentSize.height)
        let frame = convert(rect, to: containerView)
        if completion.frame != frame { completion.frame = frame }
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        guard let editor = currentEditor() as? NSTextView else { return }
        NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(selectionChanged), name: NSTextView.didChangeSelectionNotification, object: editor)
        drawCompletion()
    }
    @objc private func selectionChanged() {
        guard let editor = currentEditor() as? NSTextView else { return }
        if editor.hasMarkedText() { model?.composerMarked = true }
        drawCompletion()
    }
    func controlTextDidChange(_ notification: Notification) {
        guard let model else { return }
        let editor = currentEditor() as? NSTextView
        let marked = editor?.hasMarkedText() == true
        if !marked {
            let draft = editor?.string ?? stringValue
            syncedDraft = draft
            if model.command != draft { model.command = draft }
        }
        model.composerMarked = marked
        drawCompletion()
    }
    func controlTextDidEndEditing(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: nil)
        completion.hide()
        completion.removeFromSuperview()
        model?.composerMarked = false
    }

    func insertTranscript(_ text: String) {
        guard let model else { return }
        let editor = currentEditor() as? NSTextView
        let draft = editor?.string ?? model.command
        let end = NSRange(location: (draft as NSString).length, length: 0)
        let selection = editor?.selectedRange() ?? end
        let insertion: String
        if selection == end, let previous = draft.last, let first = text.first,
           first.isLatinWordCharacter, previous.isLatinWordCharacter || ",.!?:;)".contains(previous) {
            insertion = " " + text
        } else { insertion = text }
        if let editor {
            editor.insertText(insertion, replacementRange: selection)
            model.command = editor.string
        } else { model.command += insertion }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText(), let model else { return false }
        if model.commandThinking { return true }
        if model.retryHint != nil, model.dialogueHint == nil, textView.string.isEmpty {
            if selector == #selector(NSResponder.moveRight(_:)) {
                model.acceptRetryHint()
                sync(continuing: model.conversationTaskID != nil)
                return true
            }
            if selector == #selector(NSResponder.insertNewline(_:)) { return true }
        }
        let suggestions = model.updatingSuggestions ? [] : model.commandSuggestions
        switch selector {
        case #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteForward(_:)):
            guard let index = model.selectedCommandSuggestion, suggestions.indices.contains(index),
                  textView.selectedRange().length == 0 else { return false }
            model.deleteCommandSuggestion(suggestions[index])
            return true
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            if textView.string.isEmpty, model.dialogueHint != nil {
                model.moveDialogueChoice(selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1)
                sync(continuing: model.conversationTaskID != nil)
                return true
            }
            guard !model.updatingSuggestions, let first = model.commandSuggestionRows.first?.offset else { return false }
            model.predictionEngine.freezeSuggestions()
            if selector == #selector(NSResponder.moveDown(_:)) {
                model.selectedCommandSuggestion = min(suggestions.count - 1, (model.selectedCommandSuggestion ?? (first - 1)) + 1)
            } else {
                let previous = (model.selectedCommandSuggestion ?? suggestions.count) - 1
                model.selectedCommandSuggestion = previous < first ? nil : previous
            }
            return true
        case #selector(NSResponder.moveRight(_:)):
            if textView.string.isEmpty, model.dialogueHint != nil {
                model.acceptDialogueChoice()
                sync(continuing: model.conversationTaskID != nil)
                return true
            }
            let index = model.selectedCommandSuggestion ?? 0
            guard textView.selectedRange() == NSRange(location: (textView.string as NSString).length, length: 0),
                suggestions.indices.contains(index)
            else { return false }
            model.acceptCommandSuggestion(at: index, submit: false)
            sync(continuing: model.conversationTaskID != nil)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            if model.voiceInput.active { return true }
            if let index = model.selectedCommandSuggestion ?? (model.command.isEmpty ? 0 : nil), suggestions.indices.contains(index) {
                model.acceptCommandSuggestion(at: index, submit: true)
            } else { model.sendCommand() }
            return true
        default: return false
        }
    }
}

@MainActor
final class CommandEditorContainer: NSView {
    let field: CommandTextField
    init(model: AppModel) {
        field = CommandTextField(model: model)
        super.init(frame: .zero)
        field.frame = bounds
        field.autoresizingMask = [.width, .height]
        addSubview(field)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout()
        field.drawCompletion()
    }
}

private extension Character {
    var isLatinWordCharacter: Bool {
        guard let scalar = unicodeScalars.first else { return false }
        return (scalar.isASCII || (0x00c0...0x024f).contains(scalar.value)) && (isLetter || isNumber)
    }
}

struct CommandEditor: NSViewRepresentable {
    @ObservedObject var model: AppModel
    let continuing: Bool
    func makeNSView(context: Context) -> CommandEditorContainer { CommandEditorContainer(model: model) }
    func updateNSView(_ container: CommandEditorContainer, context: Context) { container.field.sync(continuing: continuing) }
}

struct DictationIndicator: View {
    @ObservedObject var voice: CommandDictation
    let chinese: Bool
    @Environment(\.calmReducedMotion) private var reduced
    var body: some View {
        switch voice.phase {
        case .idle: EmptyView()
        case .listening:
            if reduced {
                Image(systemName: "mic.fill").foregroundStyle(.tint).accessibilityLabel(chinese ? "正在听写" : "Listening")
            } else {
                HStack(spacing: 2) {
                    ForEach(0..<5) { index in
                        let weight = Double(3 - abs(2 - index)) / 3
                        Capsule().frame(width: 2, height: 3 + (4 + 10 * voice.level) * weight)
                    }
                }
                .foregroundStyle(.tint)
                .animation(.easeOut(duration: 0.10), value: voice.level)
                .accessibilityElement(children: .ignore).accessibilityLabel(chinese ? "正在听写" : "Listening")
            }
        case .preparing, .transcribing:
            if reduced {
                Image(systemName: voice.phase == .preparing ? "mic" : "text.cursor")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(voice.phase == .preparing ? (chinese ? "正在准备麦克风" : "Preparing microphone") : (chinese ? "正在转写" : "Transcribing"))
            } else {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(voice.phase == .preparing ? (chinese ? "正在准备麦克风" : "Preparing microphone") : (chinese ? "正在转写" : "Transcribing"))
            }
        }
    }
}
