#if DEBUG
import AppKit
import SwiftUI
import WebKit

@MainActor
enum InstalledAppearanceCheck {
    static func run(folder: URL, runtime: any TaskCodeExecuting) async throws -> [String] {
        let projects = try InstalledProject.load()
        let panel = NSPanel(contentRect: NSRect(x: -16000, y: -16000, width: 300, height: 356),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.orderBack(nil)
        defer { panel.orderOut(nil); panel.contentView = nil; panel.close() }
        var checks = [String]()
        let catalog = LibraryPreviewRenderer()
        for project in projects {
            guard let sample = await catalog.example(project, dark: false, accent: "#867bb4"),
                  let data = sample.tiffRepresentation, let pixels = NSBitmapImageRep(data: data),
                  let png = pixels.representation(using: .png, properties: [:]) else {
                throw AppError.message("Could not render the bundled interface for " + project.key)
            }
            try png.write(to: folder.appendingPathComponent(project.key + "-preview.png"))
            try StateMachineCheck.require(sample.size == NSSize(width: 340, height: 206) && pixels.pixelsWide >= 680,
                project.key + " renders a high-resolution tool preview from the distributed project", &checks)
            let surface = try project.make()
            var values = surface.state
            for source in surface.runtime?.sources ?? [] { values[source.key] = source.value(at: Date()) }
            let session = CardAppSession()
            session.isolated = true
            let web = surface.markup.program == nil ? WKWebView(frame: .zero) : session.makeView()
            defer { session.invalidate(); panel.contentView = nil }
            panel.contentView = web
            panel.setContentSize(NSSize(width: 300, height: 356))
            web.appearance = NSAppearance(named: .aqua)
            if surface.markup.program != nil {
                session.load(surface.markup, state: values)
                try await GoalProtocolCheck.waitFor { session.ready || session.issue != nil }
                if let issue = session.issue { throw AppError.message(project.key + " " + issue) }
            } else {
                // Load the shipped markup with fixtures only. No data provider or model is started.
                web.navigationDelegate = nil
                let state = HTMLCardView.renderState(values, compact: false, formMode: true)
                web.loadHTMLString(HTMLCardView.document(fragment: surface.markup.html, css: surface.markup.css,
                    initialState: state), baseURL: nil)
                try await GoalProtocolCheck.waitFor {
                    guard !web.isLoading else { return false }
                    return try await web.evaluateJavaScript("!!document.querySelector('#surface :is(button,select,input)')") as? Bool == true
                }
            }
            for width in [300, 560] {
                let dark = width > 300
                panel.setContentSize(NSSize(width: width, height: 356))
                web.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                _ = try await web.evaluateJavaScript("""
                    document.documentElement.style.colorScheme='\(dark ? "dark" : "light")';
                    document.body.style.background='\(dark ? "#24222b" : "#faf9fc")';
                    """)
                try await Task.sleep(for: .milliseconds(90))
                let fit = try await web.evaluateJavaScript("""
                    (() => {
                      const root=document.querySelector('#surface') || document.body;
                      const visible=[...root.querySelectorAll('button,select,input,textarea')].filter(n=>n.offsetHeight && n.offsetWidth);
                      return innerWidth===\(width) && visible.length>0 && root.scrollWidth<=root.clientWidth+1 &&
                        visible.every(el=>{const box=el.getBoundingClientRect();return box.left>=-1 && box.right<=innerWidth+1});
                    })()
                    """) as? Bool
                let config = WKSnapshotConfiguration()
                config.snapshotWidth = NSNumber(value: width)
                let image = try await web.takeSnapshot(configuration: config)
                guard let pixels = image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)),
                      let png = pixels.representation(using: .png, properties: [:]) else { throw PipelineFailure.execution }
                try png.write(to: folder.appendingPathComponent("\(project.key)-\(width).png"))
                try StateMachineCheck.require(fit == true, "\(project.key) controls fit at \(width)pt", &checks)
                if width == 300, let check = surface.checks?.first(where: { !$0.expected.isEmpty }),
                   let code = surface.actions.first(where: { $0.id == check.action })?.code {
                    let result = try await LocalActionResult.run(code, fields: surface.fields, submitted: check.input,
                        state: surface.state, journal: surface.journal, runtime: runtime)
                    let updated = HTMLCardView.renderState(result.values, compact: false, appearance: .light,
                        formMode: true, reduceMotion: true)
                    let changed = try await web.evaluateJavaScript("""
                        (() => {
                          const button = document.querySelector('button[data-action="\(check.action)"]');
                          const before = button.getBoundingClientRect();
                          window.updateCard(\(JSONText.encode(updated)));
                          const after = button.getBoundingClientRect();
                          const outputs = [...document.querySelectorAll('output[data-bind]')];
                          const figure = document.querySelector('.instrument header svg');
                          if (figure) {
                            const data = \(JSONText.encode(updated));
                            data.values.answer = '123456.789 km/h';
                            window.updateCard(data);
                            const reading = document.querySelector('.instrument output');
                            const box = reading.getBoundingClientRect();
                            const select = document.querySelector('.instrument select');
                            if (box.right > figure.getBoundingClientRect().left || reading.scrollWidth > reading.clientWidth+1 ||
                                Math.abs(button.getBoundingClientRect().top - before.top) >= 1 ||
                                (select && select.offsetHeight !== document.querySelector('.instrument input').offsetHeight)) return false;
                            window.updateCard(\(JSONText.encode(updated)));
                          }
                          return Math.abs(before.top-after.top)<1 && before.left===after.left &&
                            Object.entries(\(JSONText.encode(check.expected))).every(([key,value]) =>
                              outputs.some(el => el.dataset.bind === key && el.textContent === value &&
                                (!Number.isFinite(Number(value)) || Number(el.style.getPropertyValue('--reading')) === Number(value))));
                        })()
                        """) as? Bool
                    try StateMachineCheck.require(changed == true, "\(project.key) displays the calculated value and keeps the action in place", &checks)
                }
            }
        }
        return checks
    }
}
#endif
