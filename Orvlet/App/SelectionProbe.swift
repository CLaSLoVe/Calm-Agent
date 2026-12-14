import AppKit

/// A private, windowless second process exposes a known selection over macOS Accessibility.
@MainActor
enum SelectionProbe {
    private static let sample = SelectionServiceIdentity.sample
    private final class Fixture: NSApplication {
        lazy var editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 48))
        var exposed = true
        override var accessibilityFocusedUIElement: Any? { exposed ? editor : nil }
        override func accessibilitySetValue(_ value: Any?, forAttribute attribute: NSAccessibility.Attribute) {
            if attribute.rawValue == "AXManualAccessibility" { exposed = value as? Bool == true }
            else { super.accessibilitySetValue(value, forAttribute: attribute) }
        }
    }

    static func run() -> Never {
        guard let app = Fixture.shared as? Fixture else { exit(2) }
        app.setActivationPolicy(.prohibited)
        app.editor.string = "Before " + sample + " after"
        app.editor.setSelectedRange((app.editor.string as NSString).range(of: sample))
        Task { @MainActor in
            do {
                let native = try await SelectionClient.verify()
                app.exposed = false
                let deferred = try await SelectionClient.verify()
                guard native != deferred, app.exposed else { print("Selection worker was reused or tree stayed hidden."); exit(1) }
                let refused = try await SelectionClient.capture(pid: getpid())
                guard refused.selection == nil else { print("Reader accepted its own caller."); exit(1) }
                print("Native and deferred selections matched in fresh workers \(native), \(deferred). Caller refused.")
                exit(0)
            } catch { print("Selection check failed: \(error)"); exit(1) }
        }
        app.run()
        exit(1)
    }
}
