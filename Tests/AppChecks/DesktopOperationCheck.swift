#if DEBUG
import AppKit
import Carbon

@MainActor
enum DesktopOperationCheck {
    static func run() async throws -> [String] {
        var checks: [String] = []
        var actions = 0
        let cancelled = DesktopOperation(appName: "Pages", action: .leftHalf, chinese: true) { actions += 1 }
        try StateMachineCheck.require(actions == 0 && cancelled.prompt.contains("Pages") && cancelled.prompt.contains("左半"),
                                      "The approval prompt names the app and exact action before desktop control", &checks)
        cancelled.cancel()
        do { _ = try await cancelled.approve() } catch is CancellationError {}
        try StateMachineCheck.require(actions == 0, "Dismissing the prompt permanently revokes the desktop action", &checks)

        let operation = DesktopOperation(appName: "Pages", action: .center, chinese: false) { actions += 1 }
        let result = try await operation.approve()
        do { _ = try await operation.approve() } catch is CancellationError {}
        try StateMachineCheck.require(actions == 1 && result.contains("Pages"),
                                      "One approval applies to one action and cannot be replayed", &checks)

        let expired = DesktopOperation(appName: "Pages", action: .maximize, chinese: true, expires: ContinuousClock.now) { actions += 1 }
        do { _ = try await expired.approve() } catch is AppError {}
        try StateMachineCheck.require(actions == 1, "A stale desktop prompt cannot operate a window", &checks)

        let unavailable = DesktopOperation(appName: "Pages", action: .focus, chinese: false) {
            throw AppError.message("window unavailable")
        }
        var failed = false
        do { _ = try await unavailable.approve() } catch is AppError { failed = true }
        try StateMachineCheck.require(failed, "An unverified desktop change is never reported as complete", &checks)

        let draft = "会议记录\nTextEdit \"quoted\" — 你好"
        let document = try CalendarNativeTransport.object(OSType(cDocument), form: OSType(formName),
            key: NSAppleEventDescriptor(string: "Untitled"))
        var events = [AEEventID]()
        var received: String?
        let create = DesktopOperation(appName: "TextEdit", action: .newDocument, chinese: false, preview: draft) {
            try TextEditDraft.create(draft, pid: getpid()) { request in
                events.append(request.eventID)
                if request.eventID == AEEventID(kAECreateElement) {
                    received = request.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?
                        .forKeyword(AEKeyword(cText))?.stringValue
                    return document
                }
                return NSAppleEventDescriptor(string: draft)
            }
        }
        try StateMachineCheck.require(create.preview == draft && events.isEmpty && create.prompt.contains("TextEdit"),
                                      "The entire draft is available for approval before any Apple event", &checks)
        _ = try await create.approve()
        try StateMachineCheck.require(events == [AEEventID(kAECreateElement), AEEventID(kAEGetData)] && received == draft,
                                      "TextEdit receives literal draft text and a read-back without a save or script", &checks)
        var mismatch = false
        do {
            try TextEditDraft.create(draft, pid: getpid()) { request in
                request.eventID == AEEventID(kAECreateElement) ? document : NSAppleEventDescriptor(string: "Wrong draft")
            }
        } catch { mismatch = true }
        try StateMachineCheck.require(mismatch, "A different draft body fails verification", &checks)

        let screen = CGRect(x: -1600, y: 25, width: 1600, height: 900)
        let window = CGRect(x: -1400, y: 75, width: 640, height: 480)
        try StateMachineCheck.require(DesktopOperation.Action.leftHalf.frame(for: window, in: screen)
            == CGRect(x: -1600, y: 25, width: 800, height: 900)
            && DesktopOperation.Action.rightHalf.frame(for: window, in: screen)
            == CGRect(x: -800, y: 25, width: 800, height: 900)
            && DesktopOperation.Action.center.frame(for: window, in: screen)
            == CGRect(x: -1120, y: 235, width: 640, height: 480)
            && DesktopOperation.Action.maximize.frame(for: window, in: screen) == screen,
            "Window layouts respect the target display origin, menu bar and Dock", &checks)
        return checks
    }
}
#endif
