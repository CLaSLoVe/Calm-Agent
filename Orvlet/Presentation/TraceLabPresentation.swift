#if FERRILA_TRACELAB
import SwiftUI

// A message in history, an unread indicator, or a candidate for a preview isn't
// evidence of display. Follow the actual text view, including its scroll clip.
struct TraceLabMessage: NSViewRepresentable {
    final class Marker: NSView {
        var message: UUID?
        var excerpt: String?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        var showsAnswer: Bool {
            guard !isHiddenOrHasHiddenAncestor, visibleRect.width > 0, visibleRect.height >= min(12, bounds.height),
                  bounds.height > 0 else { return false }
            guard let excerpt else { return true }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3
            let height = (excerpt as NSString).boundingRect(with: NSSize(width: bounds.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: 13), .paragraphStyle: paragraph]).height
            return height <= bounds.height + 1
        }
    }
    let session: TraceLabSession
    let message: UUID
    var excerpt: String?
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ marker: Marker, context: Context) {
        if marker.message != message, session.replies[message] != nil { session.observe() }
        marker.message = message
        marker.excerpt = excerpt
        session.markers.add(marker)
    }
}

extension TraceLabSession {
    enum Surface: Hashable { case command, answers, card(UUID) }
    struct WindowRecord {
        let id: UUID
        let window: ObjectIdentifier
        let box: [Int]?
    }
    struct CardResult {
        let request: UUID
        let inspectImages: Bool
        let artifact: UUID?
        let revision: Int?
        let reading: UUID?
    }

    func invoke() {
        let event = TraceLabEvent(event: .invoke)
        closeCommand()
        invocation = event.id
        record(event)
        observe()
    }

    func closeCommand() {
        invocation = nil
        hide(.command)
    }

    private func hide(_ surface: Surface) {
        if let old = surfaces.removeValue(forKey: surface) { record(.init(event: .hidden, id: old.id)) }
    }

    private func visible(_ window: NSWindow) -> Bool {
        guard window.isVisible, !window.isMiniaturized, window.alphaValue > 0, !window.ignoresMouseEvents,
              !NSApp.isHidden else { return false }
        #if DEBUG
        if log?.model.isLiveTest == true { return true }
        #endif
        return window.isOnActiveSpace && window.occlusionState.contains(.visible) &&
            NSScreen.screens.contains { $0.frame.intersects(window.frame) }
    }

    static func box(_ frame: CGRect, on screen: CGRect) -> [Int]? {
        let rect = frame.integral
        guard !rect.isEmpty, screen.contains(rect) else { return nil }
        return [Int(rect.minX - screen.minX), Int(screen.maxY - rect.maxY), Int(rect.width), Int(rect.height)]
    }

    private func show(_ surface: Surface, in window: NSWindow, frame: CGRect? = nil) {
        // Multiple displays have no unambiguous mapping to the experiment monitor.
        let box = NSScreen.screens.count == 1 ? window.screen.flatMap { Self.box(frame ?? window.frame, on: $0.frame) } : nil
        let key = ObjectIdentifier(window)
        if let previous = surfaces[surface], previous.window == key, previous.box == box { return }
        hide(surface)
        let id = surface == .command ? invocation ?? UUID() : UUID()
        if surface == .command { invocation = nil }
        surfaces[surface] = WindowRecord(id: id, window: key, box: box)
        record(.init(event: .shown, id: id, box: box))
    }

    func observeCommand() {
        guard let model = log?.model else { return }
        guard model.commandPanelVisible, let field = model.composerField, let window = field.window,
              visible(window) else { hide(.command); return }
        if surfaces[.command] == nil {
            guard field.isEditable, field.isEnabled, !model.commandThinking, !field.isHiddenOrHasHiddenAncestor,
                  let editor = field.currentEditor(), editor.isEditable, window.firstResponder === editor,
                  window.isKeyWindow || model.isLiveTest else { return }
        }
        show(.command, in: window)
    }

    func observe() {
        observation?.cancel()
        observation = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(1)
            while !Task.isCancelled, let self, self.log?.session === self {
                self.sample()
                do { try await Task.sleep(for: .milliseconds(ContinuousClock.now < deadline ? 16 : 80)) } catch { return }
            }
        }
    }

    func bindCard(_ id: UUID, request: UUID, inspectImages: Bool) {
        guard let model = log?.model, let task = model.sideTasks.first(where: { $0.id == id }) else { return }
        let selected = model.work.view(id)?.selected
        results[id] = CardResult(request: request, inspectImages: inspectImages, artifact: selected,
                                 revision: selected.flatMap { model.work.artifact($0)?.revision },
                                 reading: task.reading?.messageID)
    }

    private func display(_ id: UUID) {
        record(.init(event: .display, id: id))
        replies = replies.filter { $0.value != id }
        results = results.filter { $0.value.request != id }
    }

    func sample() {
        guard let log, log.session === self else { return }
        let model = log.model
        observeCommand()
        if let window = log.answerWindow, visible(window), !model.answerPreview.dismissed {
            show(.answers, in: window)
        } else { hide(.answers) }
        var cards = Set<Surface>()
        for marker in model.presentedProjects.allObjects {
            guard let id = marker.taskID, let window = marker.window, !marker.isHiddenOrHasHiddenAncestor,
                  !marker.visibleRect.isEmpty, visible(window) else { continue }
            let detached = model.detachedIDs.contains(id)
            if detached {
                guard window === model.floatingWindows.panel(for: id) else { continue }
            } else {
                guard window is ShellPanel, !model.collapsed, !model.taskShelfVisible,
                      model.selectedTaskID == id, !model.shellLayout.localVisibleContent.isEmpty else { continue }
            }
            cards.insert(.card(id))
            let frame = detached ? window.frame : window.convertToScreen(marker.convert(marker.visibleRect, to: nil))
            show(.card(id), in: window, frame: frame)
            let web = model.projectMounts.allObjects.first(where: {
                $0.id == id && $0.view?.window === window && $0.ready()
            })?.view as? CardObjectView
            if let bridge = web?.objects, !watchedCards.contains(bridge) { watchCard(bridge) }
            guard let result = results[id], model.displayedProject(id) === window,
                  let task = model.sideTasks.first(where: { $0.id == id }), !task.opensSourceByDefault,
                  task.reading?.messageID == result.reading, task.reading == nil || task.reading?.phase == .complete,
                  model.work.view(id)?.selected == result.artifact,
                  result.artifact.flatMap({ model.work.artifact($0)?.revision }) == result.revision else { continue }
            if result.inspectImages, let web { observeImage(in: web.objects, request: result.request) }
            display(result.request)
        }
        for surface in Array(surfaces.keys) {
            if case .card = surface, !cards.contains(surface) { hide(surface) }
        }
        guard !replies.isEmpty else { return }
        for marker in markers.allObjects {
            guard let message = marker.message, let id = replies[message],
                  let window = marker.window, visible(window), marker.showsAnswer else { continue }
            if window === log.answerWindow {
                guard surfaces[.answers] != nil else { continue }
                switch model.answerPreview.page {
                case .compact: guard model.answerPreviewRows.first?.message.id == message else { continue }
                case .answer(let shown, _): guard shown == message else { continue }
                case .conversations: continue
                }
            } else {
                guard model.commandPanelVisible, model.pendingNavigation == nil,
                      window === model.composerField?.window else { continue }
                if surfaces[.command] == nil, invocation == nil { show(.command, in: window) }
            }
            display(id)
        }
    }
}
#endif
