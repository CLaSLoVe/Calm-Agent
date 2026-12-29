import Combine
import Dispatch
import SwiftUI
#if canImport(OpenGL)
import OpenGL
#endif

/// WebKit collects the display's renderer information synchronously when
/// it creates the first page. That system connection can take minutes.
/// Prime just the process-wide lookup off the main thread. Web views,
/// their configuration and all AppKit interactions stay on the main actor.
@MainActor
final class WebRenderer: ObservableObject {
    static let shared = WebRenderer()
    @Published private(set) var ready = false
    private var preparation: (@Sendable () -> Void)?

    init(prepare: @escaping @Sendable () -> Void = WebRenderer.queryDisplays) {
        preparation = prepare
    }

    private nonisolated static func queryDisplays() {
        #if canImport(OpenGL)
        var info: CGLRendererInfoObj?
        var count: GLint = 0
        _ = CGLQueryRendererInfo(UInt32.max, &info, &count)
        if let info { _ = CGLDestroyRendererInfo(info) }
        #endif
    }

    func start() {
        guard let prepare = preparation else { return }
        preparation = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            prepare()
            DispatchQueue.main.async { [weak self] in self?.ready = true }
        }
    }

    func wait() async throws {
        try Task.checkCancellation()
        guard !ready else { return }
        start()
        for await finished in $ready.values where finished { break }
        try Task.checkCancellation()
    }
}

struct WebRendererContent<Content: View>: View {
    @ObservedObject private var renderer = WebRenderer.shared
    @ViewBuilder let content: () -> Content
    var body: some View {
        if renderer.ready {
            content()
        } else {
            ProgressView().controlSize(.small).onAppear { renderer.start() }
        }
    }
}
