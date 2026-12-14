import AppKit
import Combine

/// Each opening owns one observation. A suspended draft keeps its first observation
/// while a new opening can replace only the latest one.
@MainActor
final class BarContext {
    private unowned let model: AppModel
    private final class Observation {
        let id = UUID()
        var value: LauncherContext?
        var pageKey: String?
        var read: Task<Void, Never>?
        var selection: TaskSource? {
            guard let text = value?.selection?.text else { return nil }
            return .selection(text, pageKey: pageKey, id: id)
        }
    }

    private var original: Observation?
    private var latest = Observation()
    private var showAfterFocus: (@MainActor @Sendable () -> Void)?
    private(set) var needsAccessibility = false {
        didSet { if oldValue != needsAccessibility { model.objectWillChange.send() } }
    }
    init(model: AppModel) { self.model = model }

    var observation: LauncherContext? { original?.value ?? latest.value }
    var selectionObservation: LauncherContext.Selection? { original?.value?.selection ?? latest.value?.selection }
    var selections: SelectionCandidates { SelectionCandidates(selection, current: currentSelection) }
    private var canUseSelection: Bool { model.commandSessionActive && model.conversationTaskID == nil }
    var currentSelection: TaskSource? { canUseSelection ? latest.selection : nil }
    var selection: TaskSource? {
        canUseSelection ? (original?.selection ?? latest.selection) : nil
    }

    func suspend() {
        showAfterFocus = nil
        if original == nil { original = latest }
    }

    func reset() {
        showAfterFocus = nil
        original?.read?.cancel()
        original = nil
        latest.read?.cancel()
        latest = Observation()
        needsAccessibility = false
    }

    func awaitCapture() async {
        let reads = [original?.read, latest.read].compactMap { $0 }
        guard !reads.isEmpty else { return }
        do {
            try await DecisionLimit.run(seconds: 1.2) {
                for read in reads { await read.value }
            }
        } catch {
            if !Task.isCancelled { for read in reads { read.cancel() } }
        }
    }

    func reportMissingAccessibility() {
        guard model.predictionEngine.selectionAvailable else { return }
        needsAccessibility = true
        Diagnostics.record("prediction_capture", ["reasonCode": "accessibility_unavailable"])
    }

    func captureContext(from front: NSRunningApplication?, show: @escaping @MainActor () -> Void = {}) {
        if original !== latest { latest.read?.cancel() }
        latest = Observation()
        let engine = model.predictionEngine
        guard model.conversationTaskID == nil else { show(); return }
        if engine.sourceInUse, let browser = model.currentReadingSource {
            let key = PredictionEngine.sourceKey(browser)
            let id = latest.id
            let start = ProcessInfo.processInfo.systemUptime
            latest.pageKey = key
            latest.read = Task { [weak self] in
                let raw = try? await browser.evaluate(LauncherContext.webSelection) as? String
                guard let self, self.model.currentReadingSource === browser,
                      PredictionEngine.sourceKey(browser) == key, let raw, !raw.isEmpty else { return }
                self.receive(id: id, title: nil, text: raw, start: start)
            }
            show()
            return
        }
        guard engine.externalContextEnabled else { show(); return }
        #if DEBUG
        if model.isLiveTest, let fixture = externalFixture {
            captureExternal(show: show, read: fixture)
            return
        }
        #endif
        guard !model.isLiveTest, !MemoryDatabase.runsChecks,
              let front, !front.isTerminated, front.processIdentifier != getpid() else { show(); return }
        captureExternal(show: show) {
            let context = try await SelectionClient.capture(pid: front.processIdentifier)
            guard !front.isTerminated else { throw SelectionClient.Failure.unavailable }
            return context
        }
    }

    private func captureExternal(show: @escaping @MainActor () -> Void,
                                 read: @escaping @MainActor () async throws -> LauncherContext) {
        let id = latest.id
        let start = ProcessInfo.processInfo.systemUptime
        showAfterFocus = show
        // Taking focus before the one-shot read completes can collapse the source selection.
        latest.read = Task { [weak self] in
            defer { self?.reveal(id: id) }
            do {
                let context = try await read()
                guard let self, self.model.predictionEngine.externalContextEnabled else { return }
                self.receive(id: id, context: context, start: start)
            } catch {
                guard let self, !Task.isCancelled, self.latest.id == id else { return }
                if case SelectionClient.Failure.denied = error { self.reportMissingAccessibility() }
                else { Diagnostics.record("prediction_capture", ["reasonCode":"reader_unavailable"]) }
            }
        }
    }

    private func reveal(id: UUID) {
        guard latest.id == id else { return }
        let show = showAfterFocus
        showAfterFocus = nil
        if model.commandPanelVisible { show?() }
    }

    func receive(id: UUID, title: String?, text: String?, start: TimeInterval,
                 focus: LauncherContext.Focus? = nil, resource: LauncherContext.Resource? = nil) {
        receive(id: id, context: LauncherContext(title: title, text: text, focus: focus, resource: resource), start: start)
    }

    private func receive(id: UUID, context value: LauncherContext, start: TimeInterval) {
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        guard !Task.isCancelled, let slot = id == latest.id ? latest : original, slot.id == id else { return }
        guard elapsed < 1.2 else {
            Diagnostics.record("prediction_capture", ["reasonCode": "timeout", "seconds": elapsed])
            return
        }
        let reason = value.selection != nil ? "selection" : value.resource?.input.rawValue ?? value.captureReason ?? "no_selection"
        Diagnostics.record("prediction_capture", ["reasonCode": reason, "seconds": elapsed])
        slot.value = value
        needsAccessibility = false
        if showAfterFocus == nil { model.predictionEngine.observationChanged() }
    }

    #if DEBUG
    var externalFixture: (@MainActor () async throws -> LauncherContext)?
    var captureID: UUID { latest.id }
    func receiveContext(application: String?, title: String?, text: String?, start: TimeInterval,
                        focus: LauncherContext.Focus? = nil, resource: LauncherContext.Resource? = nil) {
        guard application == model.commandApplication else { return }
        receive(id: latest.id, title: title, text: text, start: start, focus: focus, resource: resource)
    }
    #endif
}

@MainActor
struct SelectionCandidates {
    private let values: [String: TaskSource]
    var handles: [String] { values.count > 1 ? values.keys.sorted() : [] }
    var identities: [UUID] { handles.compactMap { values[$0]?.selectionID } }

    init(_ original: TaskSource?, current: TaskSource? = nil) {
        if let original, let current, original.selectionID != current.selectionID {
            values = ["original":original, "current":current]
        } else if let source = original ?? current {
            values = ["selection":source]
        } else { values = [:] }
    }

    func resolve(_ handle: String?) throws -> TaskSource {
        guard let source = values[handle ?? "selection"] else {
            throw ToolArgumentError(path: "$.selectionHandle", issue: "Choose an available highlight, or ask which one to use")
        }
        return source
    }

    func metadata(share: Bool, external: Bool) -> [[String:Any]]? {
        guard !values.isEmpty else { return nil }
        let limit = 1200 / values.count
        return values.keys.sorted().compactMap { handle -> [String:Any]? in
            guard let source = values[handle], case .selection(let text, _, _) = source else { return nil }
            var item: [String:Any] = ["length":text.count]
            if values.count > 1 { item["handle"] = handle }
            if share, !source.requiresCapturePermission || external {
                item["preview"] = String(text.prefix(limit))
            }
            return item
        }
    }
}
