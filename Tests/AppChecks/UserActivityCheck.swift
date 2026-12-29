#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum UserActivityCheck {
    static func arrange(_ model: AppModel, in window: NSPanel) {
        let screen = NSScreen.main!.visibleFrame
        let size = model.fullCompactSize
        let home = NSRect(x: screen.maxX - size.width - 44, y: screen.minY + 30,
                          width: size.width, height: size.height)
        let layout = model.compactRailTucked
            ? ShellLayout.pinned(anchor: home, detail: home, size: model.shellContentSize ?? size,
                                 screen: screen, alignToCapsule: true)
            : ShellLayout.place(anchor: home, content: model.shellContentSize,
                                orientation: model.settings.compactLayout, screen: screen)
        model.shellLayout = layout
        window.setFrame(layout.frame, display: true)
    }

    static func mount(_ model: AppModel) -> NSPanel {
        let window = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                             backing: .buffered, defer: false)
        window.alphaValue = 0
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        arrange(model, in: window)
        let host = NSHostingView(rootView: ContentView(model: model))
        host.sizingOptions = []
        window.contentView = host
        window.orderBack(nil)
        return window
    }

    static func run(verify: (Bool, String) throws -> Void) async throws {
        let name = "app.orvlet.activity." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        let model = AppModel(defaults: defaults)
        model.settings.capsuleMode = .floating
        model.isLiveTest = true
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        model.settings.useFast = false
        model.persistHistory = false
        model.settings.commandBarLanguage = .chinese
        model.settings.appearance = .light
        model.predictionEngine.enabled = false
        let screen = NSScreen.main!.visibleFrame
        model.settings.compactLayout = .vertical
        let shell = mount(model)
        let strip = UserActivityStrip(model: model)
        defer {
            shell.orderOut(nil)
            shell.contentView = nil
            strip.details?.orderOut(nil)
            model.cancelDialogue()
            for task in model.sideTasks { model.readingRequests.cancel(task.id); model.removePresentation(task.id) }
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: name)
        }
        for display in [screen, NSRect(x: -1536, y: 460, width: 1536, height: 900)] {
            for x in [display.minX + 8, display.maxX - 128] {
                for y in [display.minY + 8, display.maxY - 42] {
                    let anchor = NSRect(x: x, y: y, width: 120, height: 34)
                    let slot = NSRect(x: anchor.midX - 14, y: anchor.midY - 13, width: 28, height: 26)
                    let list = UserActivityStrip.listFrame(anchor: slot, screen: display, count: 12)
                    guard display.contains(list), !list.intersects(slot) else {
                        throw AppError.message("Activity panels out of bounds")
                    }
                }
            }
        }
        try verify(true, "Dots and scrollable details fit all four corners, including a negative-origin display")
        _ = try model.startTimer(seconds: 1500, title: "专注")
        model.collapsed = true
        arrange(model, in: shell)
        func frame(_ view: NSView) -> NSRect {
            shell.convertToScreen(view.convert(view.bounds, to: nil))
        }
        let light = (0...112).map { step in
            (0..<3).map { CalmVisualStyle.progressOpacity(at: Double(step) / 40, index: $0, reduced: false) }
        }
        try verify(light[0][0] > light[0][2] && light[56][2] > light[56][0] &&
                   light[0] == light[112] && light.allSatisfy { $0.max()! > 0.8 && $0.min()! >= 0.4 } &&
                   (0..<3).allSatisfy { CalmVisualStyle.progressOpacity(at: 0.6, index: $0, reduced: true) == 0.76 },
                   "Light glides in both directions without a dark pause. Reduced motion has equal steady points")
        model.onCommandPanel = { _, _ in }
        model.commandPanelVisible = true
        model.commandUnderstandingCheck = { _ in #"{"action":"answer","message":"好"}"# }
        model.command = "你好"
        model.sendCommand()
        await model.dialogueJob?.value
        for run in model.commandRuns { await run.job?.value }
        try await Task.sleep(for: .milliseconds(220))
        try verify(!model.showsRequestProgress && model.userActivities.isEmpty && !model.commandPanelVisible &&
                   model.answerPreviewRows.first?.message.text == "好",
                   "A fast answer closes the Bar and leaves the running timer quiet")
        model.selectChat(true, restoreFocus: false)
        try verify(model.commandPanelVisible && model.command.isEmpty, "Reopening after a quick answer starts with a clean Bar")
        model.commandUnderstandingCheck = { _ in
            try await Task.sleep(for: .seconds(6))
            return #"{"action":"answer","message":"迟到的答复"}"#
        }
        model.command = "整理本周的待办事项"
        model.sendCommand()
        try await Task.sleep(for: .milliseconds(350))
        guard let dots = strip.anchor, dots.window === shell, let request = model.userActivities.first else {
            throw AppError.message("No activity indicator after submission")
        }
        let original = frame(dots)
        let rail = model.shellLayout.compact
        try verify(model.commandParked && !model.commandPanelVisible && model.userActivities.count == 1 &&
                   !shell.isKeyWindow && rail.contains(original) && abs(original.midX - rail.midX) < 1 &&
                   abs(original.midY - (rail.maxY - model.floatingStrip.grip.midY)) < 1 && request.title == model.command,
                   "Parked requests use the centre of the drag handle without a separate window or focus")
        try await SideScreenCheck.snapshot(shell, path: "/tmp/orvlet-activity-dots.png")
        model.taskShelfVisible = true
        arrange(model, in: shell)
        try await Task.sleep(for: .milliseconds(270))
        try verify(strip.anchor === dots && frame(dots) == original && !model.stackDimmed,
                   "The same three points stay fixed when the shelf opens on their left")
        try await SideScreenCheck.snapshot(shell, path: "/tmp/orvlet-activity-shelf.png")
        model.taskShelfVisible = false
        arrange(model, in: shell)
        try await Task.sleep(for: .milliseconds(250))
        try verify(strip.anchor === dots && frame(dots) == original && !model.stackDimmed,
                   "Collapsing and the idle timeout cannot move or hide the progress indicator")
        func hover(_ surface: NSResponder, _ inside: Bool) throws {
            let view = (surface as? NSWindow)?.contentView ?? (surface as? NSView)
            guard let tracking = view?.trackingAreas.first(where: { ($0.owner as? NSResponder) === surface }),
                  let event = NSEvent.enterExitEvent(with: inside ? .mouseEntered : .mouseExited,
                    location: .zero, modifierFlags: [], timestamp: 0, windowNumber: view?.window?.windowNumber ?? 0,
                    context: nil, eventNumber: 1, trackingNumber: 1, userData: nil) else {
                throw AppError.message("Missing activity tracking area")
            }
            if inside { (tracking.owner as? NSResponder)?.mouseEntered(with: event) }
            else { (tracking.owner as? NSResponder)?.mouseExited(with: event) }
        }
        func pressCancel(_ id: UUID) throws {
            let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            guard let view = strip.details?.contentView,
                  let button = DebugHarness.accessibleElement("cancel-user-activity-" + id.uuidString, in: view),
                  button.responds(to: action) else { throw AppError.message("Missing request cancellation control") }
            _ = button.perform(action)
        }
        try hover(dots, true)
        try hover(dots, false)
        try await Task.sleep(for: .milliseconds(250))
        try verify(strip.details == nil, "Passing across the centre never opens a distracting panel")
        try hover(dots, true)
        let deadline = ContinuousClock.now + .seconds(1)
        while strip.details?.isVisible != true && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let details = strip.details, details.isVisible else { throw AppError.message("Missing hover panel") }
        try hover(dots, false)
        try hover(details, true)
        try await Task.sleep(for: .milliseconds(300))
        try verify(details.isVisible && !details.canBecomeKey && !details.frame.intersects(original),
                   "Hovering from the dots to details keeps cancellation accessible without taking focus")
        try await SideScreenCheck.snapshot(details, path: "/tmp/orvlet-activity-request.png")
        let pending = model.dialogueJob
        try pressCancel(request.id)
        await pending?.value
        try await Task.sleep(for: .milliseconds(80))
        try verify(!model.showsRequestProgress && !details.isVisible && !model.commandPanelVisible && !model.commandThinking &&
                   model.userActivities.isEmpty, "Cancelling a parked request stops work and closes its list quietly")

        var paints: [String: (String) -> Void] = [:]
        model.readingRequests.completionCheck = { payload, paint in
            paints[payload.last?["content"] ?? ""] = paint
            try await Task.sleep(for: .seconds(8))
            return "迟到的结果"
        }
        func begin(_ text: String) -> UUID {
            let id = UUID()
            let message = model.appendMessage(text, isUser: true, taskID: id)
            model.readingRequests.begin(text, id: id, messageID: message, intent: .summary, input: .inline)
            return id
        }
        model.settings.reduceMotion = true
        model.settings.appearance = .dark
        model.settings.compactLayout = .horizontal
        let first = begin("整理上周会议记录")
        let second = begin("整理本周会议记录")
        arrange(model, in: shell)
        try await Task.sleep(for: .milliseconds(420))
        guard let next = strip.anchor, let one = model.userActivities.first(where: { $0.title == "整理上周会议记录" }),
              let late = paints[one.title] else { throw AppError.message("No parallel activity") }
        let grip = model.shellLayout.compact.stripRect(model.floatingStrip.grip)
        let toolbar = model.shellLayout.compact.stripRect(model.floatingStrip.toolbar)
        try verify(next.window === shell && abs(frame(next).midX - grip.midX) < 1 &&
                   abs(frame(next).midY - grip.midY) < 1 && !frame(next).intersects(toolbar),
                   "The horizontal progress indicator stays centered in the grip and clear of toolbar controls")
        guard let container = shell.contentView,
              let control = DebugHarness.accessibleElement("user-activity-dots", in: container) else {
            throw AppError.message("Missing progress button")
        }
        _ = control.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
        try await Task.sleep(for: .milliseconds(100))
        guard let list = strip.details else { throw AppError.message("Missing parallel activity list") }
        try await SideScreenCheck.snapshot(list, path: "/tmp/orvlet-activity-parallel.png")
        try await SideScreenCheck.snapshot(shell, path: "/tmp/orvlet-activity-reduced.png")
        try verify(model.userActivities.count == 2 && model.showsRequestProgress && list.isVisible && list.frame.height > 100,
                   "Two concurrent requests share one indicator and have separate rows with reduced motion")
        try pressCancel(one.id)
        try await Task.sleep(for: .milliseconds(80))
        try verify(model.userActivities.count == 1 && strip.anchor === next && model.showsRequestProgress &&
                   model.sideTasks.first(where: { $0.id == first })?.reading?.phase == .stopped &&
                   model.sideTasks.first(where: { $0.id == second })?.reading?.phase == .streaming,
                   "The chosen request stops without cancelling its concurrent sibling")
        model.readingRequests.retry(first)
        model.cancelUserActivity(one.id)
        late("不应展示")
        try verify(model.userActivities.count == 2 && model.sideTasks.first(where: { $0.id == first })?.reading?.answer == "",
                   "Stale cancellation and late text cannot affect a retry of the same message")
        try hover(list, false)
        let closeDeadline = ContinuousClock.now + .seconds(1)
        while list.isVisible && ContinuousClock.now < closeDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try verify(!list.isVisible && model.showsRequestProgress, "Leaving details hides only the list")
        model.readingRequests.stop(first)
        model.readingRequests.stop(second)
        model.readingRequests.completionCheck = { _, _ in
            try await Task.sleep(for: .milliseconds(340))
            return "已完成"
        }
        model.readingRequests.submit("压缩到两句话", id: second)
        try await Task.sleep(for: .milliseconds(100))
        try verify(model.userActivities.count == 1 && model.userActivities.first?.title == "压缩到两句话",
                   "A card follow-up shows its latest request")
        try await Task.sleep(for: .milliseconds(340))
        try verify(model.userActivities.isEmpty && !model.showsRequestProgress, "The last completed request clears the indicator")

        let owner = UUID()
        model.queuedTaskRequests = ["请求一", "请求二"].map {
            TaskUserRequest(taskID: owner, text: $0, messageID: model.appendMessage($0, isUser: true, taskID: owner))
        }
        guard let queued = model.userActivities.first(where: { $0.title == "请求二" }) else {
            throw AppError.message("Missing queued request")
        }
        model.cancelUserActivity(queued.id)
        try verify(model.queuedTaskRequests.map(\.text) == ["请求一"], "Cancelling one queued request preserves the other for the same card")
        model.queuedTaskRequests = []

        let runs = ["核对报告中的数字", "整理明天的日程"].map { title in
            let run = RequestRun(model: model)
            run.intent = title
            run.job = Task { try? await Task.sleep(for: .seconds(8)) }
            return run
        }
        model.commandRuns = runs
        model.cancelUserActivity(runs[0].runID)
        try verify(runs[0].job?.isCancelled == true && runs[1].job?.isCancelled == false &&
                   model.userActivities.map(\.id) == [runs[1].runID],
                   "Cancelling an agent request targets its own job even when another started later")
        runs[1].job?.cancel()
        model.commandRuns = []

        model.commandPanelVisible = true
        model.commandUnderstandingCheck = { _ in #"{"action":"reading","intent":"translation","source":"inline"}"# }
        model.command = "翻译为中文：Come back soon."
        model.readingRequests.completionCheck = { _, _ in
            try await Task.sleep(for: .seconds(6))
            return "迟到的译文"
        }
        model.sendCommand()
        await model.dialogueJob?.value
        try await Task.sleep(for: .milliseconds(240))
        guard let delivery = model.userActivities.first, model.commandParked, model.showsRequestProgress && strip.anchor != nil else {
            throw AppError.message("No activity while awaiting first text")
        }
        model.collapsed = false
        model.pinned = true
        model.taskShelfVisible = true
        arrange(model, in: shell)
        try await Task.sleep(for: .milliseconds(260))
        guard let pinned = strip.anchor, model.shellLayout.frame.contains(frame(pinned)), model.detailControlsVisible else {
            throw AppError.message("Missing inline progress in pinned mode")
        }
        try await SideScreenCheck.snapshot(shell, path: "/tmp/orvlet-activity-pinned.png")
        try verify(model.shellLayout.presentedCompact.isEmpty && pinned.window === shell,
                   "Pinning the card moves the request control into its own toolbar without a floating badge")
        model.taskShelfVisible = false
        model.pinned = false
        model.collapsed = true
        arrange(model, in: shell)
        model.cancelUserActivity(delivery.id)
        try await Task.sleep(for: .milliseconds(80))
        try verify(!model.commandSessionActive && !model.commandThinking && !model.showsRequestProgress && model.userActivities.isEmpty,
                   "Stopping before first text releases the parked session without reopening it")
    }
}
#endif
