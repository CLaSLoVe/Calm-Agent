import AppKit

/// An approval suspends its caller. App-modal alerts also disable the menu bar
/// in a menu-only app, including Quit, even if their window is no longer visible.
@MainActor
final class OperationPrompts: NSObject {
    enum Editor: Hashable { case address, name(UUID) }

    private struct Request {
        let id: UUID
        let alert: NSAlert
        let deadline: ContinuousClock.Instant?
        let reply: CheckedContinuation<NSApplication.ModalResponse, Never>
    }

    private var pending: [Request] = []
    private var editing = Set<Editor>()
    private(set) var isClosing = false
    private let show: @MainActor (NSWindow) -> Void

    init(show: @escaping @MainActor (NSWindow) -> Void = { window in
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.center()
        if window.initialFirstResponder is NSTextField && NSApp.isActive {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }
    }) {
        self.show = show
    }

    /// Direct edits can take as long as the user needs. Authorizations always expire.
    func edit(_ editor: Editor, alert: NSAlert, field: NSTextField, validate: (String) -> String? = { _ in nil }) async -> String? {
        guard editing.insert(editor).inserted else { return nil }
        defer { editing.remove(editor) }
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        while let response = try? await enqueue(alert, until: nil), response == .alertFirstButtonReturn {
            guard let error = validate(field.stringValue) else { return field.stringValue }
            alert.informativeText = error
        }
        return nil
    }

    func answer(_ alert: NSAlert, until deadline: ContinuousClock.Instant) async throws -> NSApplication.ModalResponse {
        try await enqueue(alert, until: deadline)
    }

    private func enqueue(_ alert: NSAlert, until deadline: ContinuousClock.Instant?) async throws -> NSApplication.ModalResponse {
        try Task.checkCancellation()
        guard !isClosing else { throw CancellationError() }
        let id = UUID()
        let timeout = deadline.map { deadline in
            Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                self?.finish(id, with: .abort)
            }
        }
        defer { timeout?.cancel() }
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                pending.append(Request(id: id, alert: alert, deadline: deadline, reply: reply))
                if pending.count == 1 { presentFirst() }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id, with: .abort) }
        }
        try Task.checkCancellation()
        guard !isClosing, response != .abort, deadline.map({ .now < $0 }) ?? true else { throw CancellationError() }
        return response
    }

    private func presentFirst() {
        while let first = pending.first, let deadline = first.deadline, deadline <= .now {
            pending.removeFirst().reply.resume(returning: .abort)
        }
        guard let request = pending.first else { return }
        let alert = request.alert
        alert.layout()
        for button in alert.buttons {
            button.target = self
            button.action = #selector(choose)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(closed),
                                               name: NSWindow.willCloseNotification, object: alert.window)
        show(alert.window)
    }

    @objc private func choose(_ sender: NSButton) {
        guard let request = pending.first, let index = request.alert.buttons.firstIndex(where: { $0 === sender }) else { return }
        let answers: [NSApplication.ModalResponse] = [.alertFirstButtonReturn, .alertSecondButtonReturn, .alertThirdButtonReturn]
        finish(request.id, with: answers.indices.contains(index) ? answers[index] : .abort)
    }

    @objc private func closed(_ notification: Notification) {
        guard let request = pending.first, notification.object as? NSWindow === request.alert.window else { return }
        finish(request.id, with: .abort)
    }

    private func finish(_ id: UUID, with answer: NSApplication.ModalResponse) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let request = pending.remove(at: index)
        if index == 0 {
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: request.alert.window)
            request.alert.window.orderOut(nil)
        }
        request.reply.resume(returning: answer)
        if index == 0 { presentFirst() }
    }

    func cancelAll() {
        isClosing = true
        // Drop queued requests before the visible one so none are shown on exit.
        while let request = pending.last { finish(request.id, with: .abort) }
    }
}
