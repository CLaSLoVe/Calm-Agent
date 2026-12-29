#if FERRILA_TRACELAB
import WebKit

extension TraceLabSession {
    private static let observer = Bundle.main.url(forResource: "trace-lab", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    func watchCard(_ bridge: CardObjects) {
        guard let script = Self.observer, bridge.mount?.ready() == true else { return }
        watchedCards.add(bridge)
        bridge.call(script, ["session": token.uuidString])
    }

    func stopObservingCards() {
        for bridge in watchedCards.allObjects {
            bridge.call("window.ferrilaExperiment?.stop()")
        }
    }

    func observeImage(in bridge: CardObjects, request: UUID) {
        guard let binding = bridge.binding(), let web = bridge.web else { return }
        web.callAsyncJavaScript("return await window.ferrilaExperiment?.firstImage()", arguments: [:],
                                in: nil, in: CardObjects.world) { [weak self] value in
            guard let self, binding.current(), case .success(let flag) = value, flag as? Bool == true else { return }
            self.imageReady(request)
        }
    }
}
#endif
