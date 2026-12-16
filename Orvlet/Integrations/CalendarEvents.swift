import EventKit
import Foundation

/// Raw calendar identifiers and undisclosed fields stay with the host. The
/// model only receives request-local handles and the fields it actually needs.
nonisolated struct ScheduleCalendar:Encodable, Equatable, Sendable {
    let id:String
    let title:String
    let writable:Bool
}

nonisolated struct ScheduleEvent:Encodable, Equatable, Sendable {
    let calendar:ScheduleCalendar
    var identifier:String
    let occurrence:Date?
    var modified:Date?
    let repeating:Bool
    let attendees:Int
    var details:Details

    struct Details:Encodable, Equatable, Sendable {
        var title:String
        var start:Date
        var end:Date
        var allDay:Bool
        var timeZone:String?
        var location:String
        var notes:String
        var url:String
    }

    func identifies(_ other:Self) -> Bool {
        calendar.id == other.calendar.id && identifier == other.identifier &&
            (!repeating || (occurrence ?? details.start) == (other.occurrence ?? other.details.start))
    }
}

protocol ScheduleStore:Sendable {
    func calendars() async throws -> [ScheduleCalendar]
    func events(start:Date,end:Date,calendar:String?) async throws -> [ScheduleEvent]
    /// Return the identity to look up in an independent read after the write.
    func commit(_ before:ScheduleEvent, change:ScheduleEvent.Details?,
                authorize:@escaping @MainActor @Sendable () throws -> Void) async throws -> ScheduleEvent
}

/// EventKit objects stay on this actor. Fetching a large date range must never
/// block the main thread. Each mutation reloads the exact observed occurrence.
actor SystemSchedule:ScheduleStore {
    private func store() throws -> EKEventStore {
        try Task.checkCancellation()
        guard EKEventStore.authorizationStatus(for:.event) == .fullAccess else { throw CocoaError(.fileReadNoPermission) }
        return EKEventStore()
    }

    private func summary(_ value:EKCalendar) -> ScheduleCalendar {
        ScheduleCalendar(id:value.calendarIdentifier,title:value.title,writable:value.allowsContentModifications)
    }

    private func event(_ value:EKEvent) throws -> ScheduleEvent {
        guard let key = value.eventIdentifier, !key.isEmpty, let calendar = value.calendar,
              let start = value.startDate, let end = value.endDate else { throw CalendarSnapshotChanged() }
        return ScheduleEvent(calendar:summary(calendar),identifier:key,occurrence:value.occurrenceDate,
            modified:value.lastModifiedDate,repeating:value.hasRecurrenceRules || value.isDetached,
            attendees:value.attendees?.count ?? 0,details:.init(title:value.title ?? "",start:start,end:end,
            allDay:value.isAllDay,timeZone:value.timeZone?.identifier,location:value.location ?? "",
            notes:value.notes ?? "",url:value.url?.absoluteString ?? ""))
    }

    func calendars() throws -> [ScheduleCalendar] {
        try store().calendars(for:.event).map(summary)
    }

    private func matching(_ db:EKEventStore,start:Date,end:Date,calendar:String?) throws -> [EKEvent] {
        var sources:[EKCalendar]?
        if let calendar {
            guard let item = db.calendar(withIdentifier:calendar) else { throw CalendarSnapshotChanged() }
            sources = [item]
        }
        let criteria = db.predicateForEvents(withStart:start,end:end,calendars:sources)
        return db.events(matching:criteria)
    }

    func events(start:Date,end:Date,calendar:String?) throws -> [ScheduleEvent] {
        let db = try store()
        return try matching(db,start:start,end:end,calendar:calendar).map { row in
            try Task.checkCancellation()
            return try event(row)
        }
    }

    func commit(_ before:ScheduleEvent, change:ScheduleEvent.Details?,
                authorize:@escaping @MainActor @Sendable () throws -> Void) async throws -> ScheduleEvent {
        let db = try store()
        let rows = try matching(db,start:before.details.start.addingTimeInterval(-1),
                                end:before.details.start.addingTimeInterval(1),calendar:before.calendar.id)
        let matches = try rows.filter { before.identifies(try event($0)) }
        guard matches.count == 1, let selected = matches.first, try event(selected) == before,
              selected.calendar.allowsContentModifications else { throw CalendarSnapshotChanged() }
        let old = before.details
        if let change {
            if change.title != old.title { selected.title = change.title }
            if change.allDay != old.allDay { selected.isAllDay = change.allDay }
            if change.start != old.start { selected.startDate = change.start }
            if change.end != old.end { selected.endDate = change.end }
            if change.timeZone != old.timeZone { selected.timeZone = change.timeZone.flatMap(TimeZone.init(identifier:)) }
            if change.location != old.location { selected.location = change.location.isEmpty ? nil : change.location }
            if change.notes != old.notes { selected.notes = change.notes.isEmpty ? nil : change.notes }
            if change.url != old.url { selected.url = change.url.isEmpty ? nil : URL(string:change.url) }
        }
        try Task.checkCancellation()
        try await authorize()
        try Task.checkCancellation()
        if change != nil {
            try db.save(selected,span:.thisEvent,commit:true)
            return try event(selected)
        }
        try db.remove(selected,span:.thisEvent,commit:true)
        return before
    }
}
