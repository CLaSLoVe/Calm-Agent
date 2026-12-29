import SwiftUI
import WebKit

struct LibraryPreview {
    var heading: String
    var text: String
    var markup: CardMarkup?
    var values = [String: String]()
    var photo: URL?
}

extension AppModel {
    func libraryPreview(_ item: LibraryItem) -> LibraryPreview {
        let trash = work.snapshot.trash?[item.id]
        let view = work.view(item.id) ?? trash?.view
        let result = view.flatMap { work.artifact($0.selected) ?? work.snapshot.recycledResults?[$0.selected]?.artifact }
        let task = libraryQuickTask(item.id) ?? result?.native ?? trash?.task ?? archivedTaskHistory.first { $0.id == item.id }
        var preview = LibraryPreview(heading: item.title, text: item.detail)
        let files = attachments(for: item.id, includingHistory: true)
        if task?.attachmentCollection == true || task?.presentation.showsImages == true {
            if let file = files.first(where: \.isImage) { preview.photo = try? attachmentURL(file) }
            if !files.isEmpty { preview.text = files.prefix(4).map(\.name).joined(separator: "\n") }
            if task?.attachmentCollection == true { return preview }
        }
        if let pad = task?.scratchpad {
            switch pad {
            case .note(let text): preview.text = String(text.prefix(440))
            case .checklist(let entries):
                preview.text = entries.prefix(5).map { ($0.done ? "✓  " : "○  ") + $0.text }.joined(separator: "\n")
            }
            return preview
        }
        if let reading = task?.reading {
            preview.text = String((reading.answer.isEmpty ? reading.prompt : reading.answer).prefix(440))
            return preview
        }
        if let file = task?.workFile ?? result?.file {
            preview.text = String(file.preview.prefix(440))
            return preview
        }
        if let task, task.opensSourceByDefault {
            preview.heading = task.sourceURL.flatMap { URL(string: $0)?.host } ?? item.title
            preview.text = [task.title, task.detail].filter { !$0.isEmpty }.joined(separator: "\n")
            return preview
        }
        let surface = task?.taskSurface ?? view.flatMap { try? surfaceForView($0) }
            ?? InstalledProject.catalog.first(where: { $0.id == item.id }).flatMap { try? $0.make() }
        let recycled = view.flatMap { work.snapshot.recycledResults?[$0.selected]?.design }
        let markup = view?.markup ?? surface?.markup ?? recycled?.markup ?? task?.presentation
        var values = surface?.state ?? result?.values ?? [:]
        if let task, task.kind != .workspace { values.merge(task.expandedDisplayState) { _, new in new } }
        if view == nil, task == nil {
            for source in surface?.runtime?.sources ?? [] { values[source.key] = source.value(at: Date()) }
        }
        values["title"] = item.title
        if let program = markup?.program {
            if let key = program.valueKey, let reading = values[key], !reading.isEmpty {
                preview.text = String(reading.prefix(440))
            }
            preview.markup = CardMarkup(html: program.html, css: program.css ?? "")
        } else {
            preview.markup = markup
            if let detail = task?.detail, !detail.isEmpty { preview.text = String(detail.prefix(440)) }
            else if let result, result.definition.privateState != true {
                let fields = result.values.keys.sorted().filter { !result.definition.fields.contains($0) }
                preview.text = fields.prefix(4).map { $0 + "   " + String((result.values[$0] ?? "").prefix(100)) }.joined(separator: "\n")
            }
        }
        preview.values = values
        return preview
    }
}

@MainActor final class LibraryPreviewRenderer {
    private var tail: Task<Void, Never>?
    private var examples: [UUID:(dark: Bool, accent: String, minute: Int, image: NSImage)] = [:]
    private lazy var web: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 340, height: 206), configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        return web
    }()

    func image(_ preview: LibraryPreview, dark: Bool, accent: String) async -> NSImage? {
        if let photo = preview.photo, let image = await CardRuntime.shared.thumbnail(photo, pixels: 800) {
            return NSImage(cgImage: image, size: .zero)
        }
        guard let card = preview.markup, !card.html.isEmpty else { return nil }
        return await render(card, values: preview.values, dark: dark, accent: accent, bundled: false)
    }

    // Only the bundled definition supplies code and example values. No saved card,
    // attachments, live services or actual task actions participate in the catalog.
    func example(_ project: InstalledProject, dark: Bool, accent: String) async -> NSImage? {
        let minute = Int(Date().timeIntervalSince1970 / 60)
        if let saved = examples[project.id], saved.dark == dark, saved.accent == accent, saved.minute == minute {
            return saved.image
        }
        guard let surface = try? project.make() else { return nil }
        var values = surface.state
        for source in surface.runtime?.sources ?? [] { values[source.key] = source.value(at: Date()) }
        if let sample = surface.checks?.first(where: { !$0.expected.isEmpty }) {
            values.merge(sample.input) { _, new in new }
            values.merge(sample.expected) { _, new in new }
        }
        values["title"] = project.title
        let image = await render(surface.markup, values: values, dark: dark, accent: accent, bundled: true)
        if let image, !Task.isCancelled { examples[project.id] = (dark, accent, minute, image) }
        return image
    }

    private func render(_ card: CardMarkup, values: [String:String], dark: Bool, accent: String,
                        bundled: Bool) async -> NSImage? {
        let prior = tail
        let job = Task<NSImage?, Never> { [weak self] in
            await prior?.value
            guard !Task.isCancelled, let self else { return nil }
            guard (try? await WebRenderer.shared.wait()) != nil else { return nil }
            let session = bundled && card.program != nil ? CardAppSession() : nil
            session?.isolated = true
            session?.accent = accent
            session?.reduceMotion = true
            let page = session?.makeView() ?? self.web
            defer { session?.invalidate() }
            @MainActor func fit(_ height: CGFloat) {
                let h = min(480, max(206, height.rounded(.up)))
                page.setFrameSize(NSSize(width: (h * 340 / 206).rounded(), height: h))
            }
            fit(bundled ? card.height : 206)
            page.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            if let session {
                session.load(card, state: values)
            } else {
                let state = HTMLCardView.renderState(values, compact: false, appearance: dark ? .dark : .light,
                                                 accent: accent, formMode: true, reduceMotion: true)
                let document = HTMLCardView.document(fragment: card.html, css: card.css, language: card.interfaceLanguage,
                                                 initialState: state, scene: card.scene)
                guard page.loadHTMLString(document, baseURL: nil) != nil else { return nil }
            }
            for _ in 0..<120 {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { page.stopLoading(); return nil }
                if session?.issue != nil { return nil }
                if !page.isLoading && session?.ready != false { break }
            }
            guard !page.isLoading, session?.ready != false, !Task.isCancelled else { return nil }
            let body = session == nil ? "document.getElementById('surface')" : "document.body"
            let measure = """
                (()=>{const el=\(body);
                if(!el || !(el.innerText.trim() || el.querySelector('svg,input,textarea,canvas'))) return 0;
                return Math.max(document.documentElement.scrollHeight,el.scrollHeight,el.getBoundingClientRect().bottom)})()
                """
            guard let height = try? await page.evaluateJavaScript(measure) as? Double, height > 0 else { return nil }
            if bundled, height > page.bounds.height { fit(height) }
            let config = WKSnapshotConfiguration()
            config.snapshotWidth = 680
            let image = try? await page.takeSnapshot(configuration: config)
            image?.size = NSSize(width: 340, height: 206)
            return image
        }
        tail = Task { _ = await job.value }
        return await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
    }
}
