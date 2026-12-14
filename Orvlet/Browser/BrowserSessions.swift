import Foundation

@MainActor
final class BrowserSessions {
    private let makePage: (UUID) -> BrowserController
    private(set) var active: BrowserController
    private(set) var parked: [UUID: BrowserController] = [:]
    private(set) var restorations: [UUID: Task<Void, Error>] = [:]

    init(makePage: @escaping (UUID) -> BrowserController) {
        self.makePage = makePage
        active = makePage(UUID())
    }

    var all: [BrowserController] {
        parked.values.sorted { $0.id.uuidString < $1.id.uuidString } + [active]
    }

    func page(_ id: UUID) -> BrowserController? {
        id == active.id ? active : parked[id]
    }

    private func requireSlot(_ message: String) throws {
        guard parked.count < 2 else { throw AppError.message(message) }
    }

    func openBackground(id: UUID = UUID()) throws -> BrowserController {
        if let existing = page(id) { return existing }
        try requireSlot("Three pages are already open. Close one from the task list, then try again.")
        let controller = makePage(id)
        parked[id] = controller
        return controller
    }

    func openNext(beforeSwitch: () -> Void) throws {
        try requireSlot("Three web tasks are already open. Close a page from its card before opening another.")
        beforeSwitch()
        parked[active.id] = active
        active = makePage(UUID())
    }

    func activate(_ id: UUID, keepCurrent: Bool) {
        guard let next = parked.removeValue(forKey: id) else { return }
        if keepCurrent { parked[active.id] = active }
        else { discard(active) }
        active = next
    }

    func replaceActive(id: UUID = UUID()) {
        discard(active)
        active = parked.removeValue(forKey: id) ?? makePage(id)
    }

    private func discard(_ controller: BrowserController) {
        restorations.removeValue(forKey: controller.id)?.cancel()
        controller.dispose()
    }

    func close(_ id: UUID) {
        if active.id == id { replaceActive() }
        else if let old = parked.removeValue(forKey: id) { discard(old) }
    }

    func restore(_ controller: BrowserController, operation: @escaping @MainActor () async throws -> Void) -> Task<Void, Error> {
        let id = controller.id
        if let existing = restorations[id] { return existing }
        let job = Task { @MainActor in
            defer {
                if page(id) === controller { restorations[id] = nil }
            }
            try Task.checkCancellation()
            try await operation()
        }
        restorations[id] = job
        return job
    }
}
