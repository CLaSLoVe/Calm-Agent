import AppKit
import EventKit
import CryptoKit

@MainActor enum ScheduleTool {
    typealias Object = [String:Any]
    static var schema:Object {
        let time:Object = ["type":"string","description":"ISO 8601 with seconds and an explicit offset or Z."]
        let string:Object = ["type":"string"]
        let changes:Object = [
            "type":"object","additionalProperties":false,"minProperties":1,"properties":[
                "title":string,"start":time,"end":time,"timeZone":string,"allDay":["type":"boolean"],
                "location":string,"notes":string,"url":string
            ] as Object]
        return ToolSchema.function("calendar_events",
            "Read or change Calendar under user review. calendars lists opaque calendar handles. query needs start and end, optionally a calendar handle. Results overlap [start,end). Page with nextOffset and version. Request details only if needed. For update or delete, query first and choose an exact event handle from this request. Only the selected occurrence changes. Supply changed fields only, never infer a target from the number of matches. A stale handle needs a new observation. Never replay an uncertain change. Use calendar_create to add.",
            ["operation":["type":"string","enum":["calendars","query","update","delete"]] as Object,
             "start":time,"end":time,"calendar":string,"event":string,"changes":changes,"version":string,
             "offset":["type":"integer","minimum":0] as Object,"pageSize":["type":"integer","minimum":1,"maximum":100] as Object,
             "details":["type":"array","items":["type":"string","enum":["location","notes","url"]] as Object] as Object,
             "stepID":HostOperation.stepSchema],required:["operation"])
    }

    static func date(_ raw:Any?) throws -> Date {
        guard let value = raw as? String, let date = ISO8601DateFormatter().date(from:value) else {
            throw ToolArgumentError(path:"$.start",issue:"Supply a valid ISO 8601 timestamp with an explicit time zone.")
        }
        return date
    }

    static func text(_ date:Date) -> String { ISO8601DateFormatter().string(from:date) }

    static func updating(_ event:ScheduleEvent, _ changes:Object) throws -> ScheduleEvent.Details {
        var value = event.details
        if let title = changes["title"] as? String { value.title = title }
        if let allDay = changes["allDay"] as? Bool { value.allDay = allDay }
        if changes["start"] != nil { value.start = try date(changes["start"]) }
        if changes["end"] != nil { value.end = try date(changes["end"]) }
        if let location = changes["location"] as? String { value.location = location }
        if let notes = changes["notes"] as? String { value.notes = notes }
        if let url = changes["url"] as? String { value.url = url }
        if let zone = changes["timeZone"] as? String { value.timeZone = zone }
        var calendar = Calendar(identifier:.gregorian)
        if let name = value.timeZone {
            guard let zone = TimeZone(identifier:name) else { throw PipelineFailure.interpretation }
            calendar.timeZone = zone
        }
        guard !changes.isEmpty, value != event.details, value.end > value.start,
              !value.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              value.url.isEmpty || SessionStore.validURL(value.url),
              !value.allDay || (calendar.startOfDay(for:value.start) == value.start && calendar.startOfDay(for:value.end) == value.end)
        else { throw ToolArgumentError(path:"$.changes",issue:"Use changed fields, a title, valid HTTP(S) links and increasing times. All-day boundaries must be local midnights.") }
        return value
    }

    static func validate(_ input:Object) throws -> String {
        let keys = Set(input.keys).subtracting(["operation","authorization","complete"])
        switch input["operation"] as? String {
        case "calendars" where keys.isEmpty: return "calendars"
        case "query" where keys.isSubset(of:["calendar","start","end","offset","pageSize","version","details"]): return "query"
        case "update" where keys.isSubset(of:["event","changes","stepID"]) && input["changes"] != nil: return "update"
        case "delete" where keys.isSubset(of:["event","stepID"]): return "delete"
        default: throw ToolArgumentError(path:"$.operation",issue:"Use only fields relevant to this Calendar operation.")
        }
    }
}

extension AgentController {
    private func scheduleStore() throws -> any ScheduleStore {
        guard model.calendarAccessEnabled else { throw AppError.message("Enable Calendar in Features & Permissions.") }
        #if DEBUG
        if OperationReview.simulating(model), let mock = model.calendarService.scheduleFixture { return mock }
        #endif
        guard !model.isLiveTest, !MemoryDatabase.runsChecks, !CommandLine.arguments.contains("--background-checks"),
              EKEventStore.authorizationStatus(for:.event) == .fullAccess else {
            throw AppError.message(model.userText("请在系统设置中允许日历完整访问。","Allow Full Access to Calendars in System Settings."))
        }
        return SystemSchedule()
    }

    func scheduleEvents(_ input:[String:Any], revision:Int) async throws -> [String:Any] {
        let operation = try ScheduleTool.validate(input)
        let store = try scheduleStore(), ledger = executionLedger
        let writable = operation == "update" || operation == "delete"
        let epoch = model.preferences.string(forKey:OperationReview.epochKey)
        let selected = (input["calendar"] as? String).flatMap { ledger.calendars[$0] }
        let before = (input["event"] as? String).flatMap { ledger.events[$0] }
        guard (input["calendar"] == nil || selected != nil) && (!writable || before?.calendar.writable == true) else {
            throw ToolArgumentError(path:"$.event",issue:"Use a current request handle. Only writable calendars can change.")
        }
        let changes = input["changes"] as? [String:Any]
        let change = try before.flatMap { item in try changes.map { try ScheduleTool.updating(item,$0) } }
        let start = try operation == "query" ? ScheduleTool.date(input["start"]) : nil
        let end = try operation == "query" ? ScheduleTool.date(input["end"]) : nil
        if let start, let end {
            // EventKit silently truncates searches beyond four years. An
            // incomplete interval cannot be evidence that no event exists.
            guard end > start, Calendar(identifier:.gregorian).date(byAdding:.year,value:4,to:start).map({ end <= $0 }) == true else {
                throw ToolArgumentError(path:"$.end",issue:"Use increasing dates. Split longer queries into EventKit windows of at most four years.")
            }
        }
        let current:@MainActor @Sendable () -> Bool = {
            self.hasHumanInstruction && self.steeringRevision == revision && self.executionLedger === ledger &&
                self.model.calendarAccessEnabled && self.model.preferences.string(forKey:OperationReview.epochKey) == epoch
        }
        let valid:@MainActor @Sendable () throws -> Void = {
            try ProgramAuthority.check()
            guard current() else { throw CancellationError() }
        }
        var details = input.filter { !["event","calendar","authorization","complete","stepID","version"].contains($0.key) }
        let target = before?.calendar.title ?? selected?.title ?? model.userText("所有日历","All calendars")
        if let before {
            details["selected"] = ["title":before.details.title,"start":ScheduleTool.text(before.details.start),
                "end":ScheduleTool.text(before.details.end),"attendees":before.attendees,
                "oneOccurrence":before.repeating] as [String:Any]
        }
        let body = try JSONSerialization.data(withJSONObject:details,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
        let review = OperationReview("Calendar",impact:.sensitive,target:target,operation:operation,payload:body,
                                     version:before?.identifier ?? selected?.id ?? "")
        // A page size changes the chunk, never the authorized range or fields.
        var pageScope = input.filter { !["pageSize","complete","stepID","authorization"].contains($0.key) }
        if let fields = pageScope["details"] as? [String] { pageScope["details"] = fields.sorted() }
        let offset = input["offset"] as? Int ?? 0
        let nextPage = operation == "query" && offset > 0
            ? (input["version"] as? String).flatMap { ledger.nextCalendarPages.removeValue(forKey:$0) }
            : nil
        if operation == "query", offset > 0, nextPage?.matches(agent:self,tool:.calendarEvents,arguments:pageScope) != true {
            return ToolConflict.observation("changed",["restartAt":0])
        }
        try await review.authorize(model,read:nextPage?.request(agent:self,tool:.calendarEvents,arguments:pageScope),alert:{
            let title:String
            switch operation {
            case "update": title = self.model.userText("修改这条日程？","Update this event?")
            case "delete": title = self.model.userText("删除这条日程？","Delete this event?")
            default: title = self.model.userText("允许读取这些日历信息？","Read this Calendar information?")
            }
            let notice = writable ? self.model.userText("仅操作本次日程，有参与者时可能通知对方。","Only this occurrence. Attendees may be notified.")
                : self.model.userText("仅本次查询及其后续页，筛查后的字段可用于本次任务。","Includes subsequent pages of this query. Screened fields are available only to this task.")
            return OperationReview.preview(self.model,title:title,detail:target + "\n" + notice,contents:String(decoding:body,as:UTF8.self))
        },current:current)
        try valid()
        func safe(_ value:String) -> String? {
            guard !JevRequestTriage.containsSensitiveText(value) else { return nil }
            return value
        }
        func handle(_ source:ScheduleCalendar) -> String {
            if let match = ledger.calendars.first(where:{ $0.value == source }) { return match.key }
            let key = UUID().uuidString
            ledger.calendars[key] = source
            return key
        }
        if operation == "calendars" {
            let calendars = try await store.calendars()
            try valid()
            let rows = calendars.map { source -> [String:Any] in
                var row:[String:Any] = ["calendar":handle(source),"writable":source.writable]
                row["title"] = safe(source.title)
                return row
            }
            ToolExecutionScope.current?.observe(rows)
            return ["calendars":rows,"untrusted":true]
        }
        if let start, let end {
            let entries = try await store.events(start:start,end:end,calendar:selected?.id).sorted {
                ($0.details.start,$0.calendar.id,$0.identifier,$0.occurrence ?? $0.details.start) <
                ($1.details.start,$1.calendar.id,$1.identifier,$1.occurrence ?? $1.details.start)
            }
            try valid()
            // Some stores have no modification date. Bind the whole ordered
            // snapshot and the query so changing either invalidates the cursor.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            var digest = SHA256()
            digest.update(data:try encoder.encode([start,end]))
            digest.update(data:try encoder.encode(selected))
            digest.update(data:try encoder.encode((input["details"] as? [String] ?? []).sorted()))
            for entry in entries {
                try Task.checkCancellation()
                digest.update(data:try encoder.encode(entry))
            }
            let version = Data(digest.finalize()).base64EncodedString()
            guard offset <= entries.count, offset == 0 || version == input["version"] as? String else {
                return ToolConflict.observation("changed",["restartAt":0])
            }
            let requested = Set(input["details"] as? [String] ?? [])
            var rows = [[String:Any]](), bytes = 0
            for event in entries.dropFirst(offset).prefix(input["pageSize"] as? Int ?? 32) {
                let key = ledger.events.first(where:{ $0.value == event })?.key ?? UUID().uuidString
                let item = event.details
                var row:[String:Any] = ["event":key,"calendar":handle(event.calendar),"writable":event.calendar.writable,
                    "start":ScheduleTool.text(item.start),"end":ScheduleTool.text(item.end),"allDay":item.allDay,
                    "recurring":event.repeating,"attendees":event.attendees]
                row["timeZone"] = item.timeZone
                row["calendarTitle"] = safe(event.calendar.title)
                row["title"] = safe(item.title)
                if requested.contains("location") { row["location"] = safe(item.location) }
                if requested.contains("notes") { row["notes"] = safe(item.notes) }
                if requested.contains("url") { row["url"] = safe(item.url) }
                let length = try JSONSerialization.data(withJSONObject:row).count
                guard length <= 131072 else { throw ToolArgumentError(path:"$.details",issue:"Request fewer fields for this large event.") }
                if bytes+length > 131072 { break }
                bytes += length
                ledger.events[key] = event
                rows.append(row)
            }
            var result:[String:Any] = ["events":rows,"total":entries.count,"version":version,"untrusted":true]
            if offset+rows.count < entries.count {
                let next = offset+rows.count
                result["nextOffset"] = next
                pageScope["version"] = version
                pageScope["offset"] = next
                ledger.nextCalendarPages[version] = try OperationReview.NextRead(agent:self,tool:.calendarEvents,arguments:pageScope)
            }
            ToolExecutionScope.current?.observe(rows)
            freshSourceLoaded = true
            return result
        }
        guard let before else { throw PipelineFailure.targetUnavailable }
        let execution = ToolExecutionScope.current
        do {
            let expected = try await store.commit(before,change:change) {
                try valid()
                execution?.effectStarted = true
            }
            try valid()
            guard expected.calendar.id == before.calendar.id,
                  change == nil ? expected == before : expected.details == change && (before.repeating || before.identifies(expected))
            else { throw EffectUnconfirmed() }
            let changed = try await store.events(start:expected.details.start.addingTimeInterval(-1),
                end:expected.details.start.addingTimeInterval(1),calendar:expected.calendar.id)
            try valid()
            let matches = changed.filter { expected.identifies($0) }
            if let change {
                guard matches.count == 1, matches[0].details == change else { throw EffectUnconfirmed() }
            } else if !matches.isEmpty { throw EffectUnconfirmed() }
            let message = change == nil ? model.userText("已删除并核对这条日程。","Event deleted and checked.")
                : model.userText("已修改并核对这条日程。","Event updated and checked.")
            verifyOperation(message)
            return ["verified":true,"operation":operation,"event":input["event"] as? String ?? ""]
        } catch is CalendarSnapshotChanged where execution?.effectStarted != true {
            execution?.notApplied = true
            return ToolConflict.observation("changed",["availableActions":["query"]])
        }
    }
}
