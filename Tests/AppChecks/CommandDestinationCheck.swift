#if DEBUG
import Foundation

@MainActor
enum CommandDestinationCheck {
    static func live(_ model: AppModel) async {
        let cases: [(String, CommandDecision.Action)] = [
            ("请交给 Codex 写一个合并 CSV 的脚本", .codex),
            ("帮我打开日历应用", .launch), ("边缘屏上放一个五分钟计时器", .timer)]
        for (text, action) in cases {
            guard let choice = try? await model.understandCommand(text, snapshot: .init(model, owner: nil, forced: false)),
                choice.action == action else { exit(1) }
        }
        exit(0)
    }

    static func run() async throws -> [String] {
        let suite = "orvlet-entry-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        defer { model.browser.dispose() }
        let calendar = LaunchableApp(url: URL(fileURLWithPath: "/System/Applications/Calendar.app"),
                                     name: "Calendar", bundleID: "com.apple.iCal", names: ["calendar", "日历"])
        let apps = [calendar]
        var checks = [String]()
        func require(_ condition: Bool, _ message: String) throws {
            try StateMachineCheck.require(condition, message, &checks)
        }
        model.applicationCache = (Date(), apps)
        var decision = #"{"action":"launch","application":"日历"}"#
        model.commandUnderstandingCheck = { _ in decision }
        var opened = [URL]()
        model.openApplicationCheck = { opened.append($0) }
        model.selectChat(true)
        model.command = "打开日历"
        model.sendCommand()
        await model.dialogueJob?.value
        guard case .approval(let launch) = model.dialogue else { throw AppError.message("Missing app approval") }
        try require(opened.isEmpty, "Foreground launch waits for explicit approval")
        model.approveDesktop(launch)
        await model.dialogueJob?.value
        try require(opened == [calendar.url] && model.commandRuns.isEmpty
                    && model.taskHistoryItems.first?.title == "打开日历"
                    && model.taskHistoryItems.first?.preview == (launch.chinese ? "已打开 Calendar" : "Opened Calendar"),
                    "The composer opens the selected bundle once and keeps the result in the original history entry")
        try require(model.feedback == nil && !model.hasUnreadReply && model.shellContentSize == nil,
                    "Opening an app leaves the compact shell unchanged without a notification or unread dot")
        decision = #"{"action":"launch","application":"Missing App"}"#
        model.selectChat(true)
        model.command = "打开我的画图软件"
        model.sendCommand()
        await model.dialogueJob?.value
        guard case .exchange = model.dialogue else { throw AppError.message("Missing application clarification") }
        try require(opened.count == 1 && model.sideTasks.isEmpty, "An unresolved launch asks in place without creating a task")
        decision = #"{"action":"launch","application":"Calendar"}"#
        model.command = "日历"
        model.sendCommand()
        await model.dialogueJob?.value
        guard case .approval(let retry) = model.dialogue else { throw AppError.message("Missing clarified approval") }
        model.approveDesktop(retry)
        await model.dialogueJob?.value
        try require(opened == [calendar.url, calendar.url] && model.feedback == nil && !model.hasUnreadReply,
                    "A reply naming the app completes the launch silently")
        decision = #"{"action":"codex"}"#
        let prompt = "用 Codex 写一个计算中位数的脚本"
        var received = [String]()
        model.codexCommandCheck = { text in
            received.append(text)
            return .init(answer: "median-result", filesDirectory: nil)
        }
        model.command = prompt
        model.sendCommand(forceNewTask: true)
        await model.dialogueJob?.value
        if let job = model.commandRuns.last?.job { await job.value }
        // Direct .codex decisions were retired. Only the separately authorized
        // handoff tool can transfer work, including follow-ups in an existing task.
        try require(!model.codexHandoffEnabled && received.isEmpty && opened.count == 2 &&
                    !model.commandThinking && !model.messages.contains { $0.text == "median-result" },
                    "A legacy direct delegation cannot bypass disabled handoff or report a fabricated result")
        guard let owner = model.messages.first?.taskID else { throw AppError.message("Missing launch conversation") }
        model.openTaskConversation(owner)
        model.codexHandoffEnabled = true
        decision = #"{"action":"codex","target":"t0"}"#
        model.command = "再加一个空列表的例子"
        model.sendCommand()
        await model.dialogueJob?.value
        try require(received.isEmpty && model.delegatedWorkspace(owner) == nil && !model.commandThinking,
                    "A conversation id alone cannot authorize a workspace handoff")
        decision = #"{"action":"codex"}"#
        model.command = "用 Codex 分析我的密码"
        model.sendCommand()
        await model.dialogueJob?.value
        try require(received.isEmpty, "Sensitive text is excluded from automatic delegation")
        return checks
    }
}
#endif
