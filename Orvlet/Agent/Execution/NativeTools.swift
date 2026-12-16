import Foundation
import WebKit

@MainActor
extension AgentController {
    func executeNativeTool(_ name: String, _ input: [String: Any], revision: Int) async throws -> [String: Any] {
        switch name {
        case "timer_start":
            guard let seconds = input["seconds"] as? Double else {
                throw AppError.message("A timer needs its duration in seconds.")
            }
            try Task.checkCancellation()
            guard revision == steeringRevision else { throw CancellationError() }
            let id = try model.startTimer(
                seconds: seconds, title: input["title"] as? String ?? "Timer", receivedAt: requestStartedAt)
            model.adoptRequestTask(.init(id: id, kind: .timer))
            let timer = model.sideTasks.first { $0.id == id }
            verifyOperation(
                timer?.finished == true ? "Time is up." : "Time remaining: " + (timer?.state["remaining"] ?? ""))
            return ["verified": true, "id": id.uuidString]
        case "calendar_events":
            return try await scheduleEvents(input,revision:revision)
        case "calendar_create":
            guard nativeRequestActive else {
                throw AppError.message(
                    "Calendar writes require a human schedule request; page content cannot authorize them.")
            }
            let draft = try JSONDecoder().decode(
                CalendarDraft.self, from: JSONSerialization.data(withJSONObject: input))
            if ProgramAuthority.context != nil {
                let data = try JSONEncoder().encode(draft)
                let review = OperationReview("Calendar",impact:.sensitive,target:draft.calendar ?? "",operation:"create",payload:data)
                try await review.authorize(model,alert:{
                    OperationReview.preview(self.model,title:self.model.userText("添加这条日程？","Add this event?"),
                        detail:draft.calendar ?? "",contents:JSONText.encode(input))
                },current:{ revision == self.steeringRevision && self.model.calendarAccessEnabled })
            }
            let allowed = await model.requestCalendarAccess()
            try Task.checkCancellation()
            guard revision == steeringRevision else { throw CancellationError() }
            guard allowed else {
                replyKind = .needsInput
                let message: String
                switch model.calendarReadiness {
                case .off, .permissionNeeded:
                    message = model.userText("请在权限设置中启用日历，然后重试。", "Enable Calendar in Features & Permissions, then retry.")
                case .calendarDataNeeded:
                    message = model.userText("请在 Ferrila 的功能与权限中允许日历完整访问，然后重试。",
                        "In Ferrila → Features & Permissions, allow full Calendar access, then retry.")
                case .calendarDataBlocked:
                    message = model.userText("请在系统设置 → 隐私与安全性 → 日历中为 Ferrila 选择完整访问，然后重试。",
                        "Choose Full Access for Ferrila in System Settings → Privacy & Security → Calendars, then retry.")
                case .blocked:
                    message = model.userText("请在系统设置 → 隐私与安全性 → 自动化中允许 Ferrila 访问日历，然后重试。",
                        "Allow Calendar in System Settings → Privacy & Security → Automation, then retry.")
                default: message = model.calendarReadiness.label
                }
                verifyEffect(message, needsInput: true)
                return ["verified": false, "status": "needs_permission"]
            }
            model.activity = "Adding to Calendar…"
            let result = try await model.calendarService.create(draft, scope: executionLedger.conflictScope,
                shouldProceed: { revision == self.steeringRevision && self.model.calendarAccessEnabled && ProgramAuthority.context?.current() != false })
            if result["verified"] as? Bool == true {
                if revision == steeringRevision {
                    verifyOperation(CalendarService.confirmation(result))
                    if let id = model.addCalendarCard(result) { model.adoptRequestTask(.init(id: id, kind: .calendar)) }
                }
            } else {
                ToolExecutionScope.current?.notApplied = true
            }
            return result
        default: throw AppError.message("Unsupported native tool.")
        }
    }

}
