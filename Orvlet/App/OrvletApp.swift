import AppKit
import QuartzCore
import SwiftUI

@main
enum OrvletEntry {
    static func main() {
        #if FERRILA_JAMENDO
        if CommandLine.arguments.dropFirst().elementsEqual(["--configure-jamendo"]) {
            guard let value = readLine(), !value.isEmpty else { exit(2) }
            do {
                try MainActor.assumeIsolated {
                    guard Jamendo.source != .saved else { return }
                    try Jamendo.configure(value)
                    guard Jamendo.source == .saved else { throw CocoaError(.fileWriteUnknown) }
                }
                return
            } catch { exit(1) }
        }
        #endif
        if CommandLine.arguments.dropFirst().elementsEqual(["--check-selection-read"]) { SelectionProbe.run() }
        if CommandLine.arguments.contains("--check-selection-access") {
            print(AXIsProcessTrusted() ? "accessibility: granted" : "accessibility: unavailable")
            return
        }
        if CommandLine.arguments.contains("--check-calendar-access") {
            NSApplication.shared.setActivationPolicy(.prohibited)
            Task { @MainActor in
                let result = await CalendarService().accessDiagnostic()
                FileHandle.standardOutput.write(Data((result + "\n").utf8))
                exit(0)
            }
            NSApplication.shared.run()
            return
        }
        if CommandLine.arguments.contains("--task-code-worker") { TaskCodeWorker.main() }
        if CommandLine.arguments.contains("--check-card-runtime") {
            NSApplication.shared.setActivationPolicy(.prohibited)
            Task { @MainActor in
                do {
                    let evidence = try await CardRuntimeDiagnostic.run(live:CommandLine.arguments.contains("--allow-live-services"))
                    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject:evidence))
                    exit(0)
                } catch {
                    FileHandle.standardError.write(Data(error.localizedDescription.utf8))
                    exit(1)
                }
            }
            NSApplication.shared.run()
            return
        }
        let args = Array(CommandLine.arguments.dropFirst())
        let reset = AgentMemoryReset.desktop
        if args == ["--finish-agent-memory-reset"] || args == ["--clear-agent-memory"] {
            do {
                if args == ["--clear-agent-memory"] {
                    guard NSRunningApplication.runningApplications(withBundleIdentifier:reset.domain)
                        .allSatisfy({ $0.processIdentifier == getpid() }) else {
                        throw AppError.message("Quit Ferrila before clearing agent memory.")
                    }
                    let lock = try reset.acquire(exclusive:true)
                    defer { close(lock) }
                    if !reset.pending { try reset.request() }
                    try reset.finish()
                } else { try reset.finishWhenIdle() }
                print("Agent memory reset complete.")
                return
            } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
        }
        var profileLock: Int32?
        if !MemoryDatabase.runsChecks {
            do { profileLock = try reset.enter() } catch {
                reportStartupFailure(error)
                return
            }
        }
        defer { if let profileLock { close(profileLock) } }
        NativeChromium.prepareApplication()
        if NativeChromium.runApplication() { return }
        #if DEBUG
            if DebugHarness.startStandalonePilot() { return }
        #endif
        OrvletApp.main()
    }

    /// No AppModel or normal status item exists when the profile fails to open.
    private static func reportStartupFailure(_ error: Error) {
        guard !CommandLine.arguments.contains("--background-checks") else {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
        let app = NSApplication.shared
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = FerrilaEdition.name
        let menu = NSMenu()
        let quit = "Quit " + FerrilaEdition.name
        menu.addItem(withTitle: quit, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = app
        item.menu = menu
        Task { @MainActor in
            let alert = NSAlert()
            alert.messageText = "Ferrila could not open its local data"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: quit)
            _ = try? await OperationPrompts().answer(alert, until: .now + .seconds(90))
            app.terminate(nil)
        }
        withExtendedLifetime(item) { app.run() }
    }
}

struct OrvletApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(after: .newItem) {
                    Button("Open address…") { delegate.model.requestAddress() }.keyboardShortcut(
                        "l", modifiers: .command)
                }
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { delegate.showSettings() }.keyboardShortcut(",", modifiers: .command)
                }
            }
    }
}

final class ShellPanel: NSPanel {
    func revealCommand(takingFocus: Bool) {
        if takingFocus { makeKeyAndOrderFront(nil) }
        else { orderFrontRegardless() }
    }

    var onMoveInteraction: ((Bool) -> Void)?
    private var movingByGesture = false
    func moveInteraction(_ active: Bool) {
        guard movingByGesture != active else { return }
        movingByGesture = active
        onMoveInteraction?(active)
    }
    // A nonactivating panel can still take keyboard focus on mouse-down.
    override var canBecomeKey: Bool { NSApp.activationPolicy() != .prohibited }
    override var canBecomeMain: Bool { false }
}
