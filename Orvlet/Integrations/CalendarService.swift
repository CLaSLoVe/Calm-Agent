import AppKit
import Carbon
import EventKit
import Foundation

struct CalendarDraft: Codable {
    var title: String
    var start: String
    var end: String?
    var timeZone: String?
    var calendar: String?
    var resolution: String?
    var location: String?
    var notes: String?
    var url: String?
    var allDay: Bool?
}
struct PreparedCalendarEvent: Codable {
    var calendar: String
    var title: String
    var start: String
    var end: String
    var location: String
    var notes: String
    var url: String
    var allDay: Bool
    var sourceTimeZone: String
    var arguments: [String] {
        ["create", calendar, title, start, end, location, notes, url, allDay ? "true" : "false"]
    }
}

@MainActor
final class CalendarService {
    #if DEBUG
        var scheduleFixture:(any ScheduleStore)?
        var runnerOverride: (([String]) async throws -> String)?
        var permissionOverride: ((Bool) async -> OSStatus)?
        var dataAuthorizationOverride: ((Bool) async -> EKAuthorizationStatus)?
        var lastAccessIssue: String?
    #endif
    var journalDirectory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Orvlet/CalendarRequests", isDirectory: true)
    static func prepare(_ draft: CalendarDraft, calendar: String, hostTimeZone: TimeZone = .current) throws
        -> PreparedCalendarEvent
    {
        guard !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, draft.title.count <= 1000,
            (draft.notes?.count ?? 0) <= 16000, (draft.location?.count ?? 0) <= 2000
        else { throw AppError.message("Calendar details are missing or too long.") }
        guard let zone = draft.timeZone.map({ TimeZone(identifier:$0) }) ?? hostTimeZone else {
            throw AppError.message("Unknown event time zone. Ask the user to clarify it.")
        }
        let allDay = draft.allDay ?? false
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = allDay ? hostTimeZone : zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        formatter.isLenient = false
        func parse(_ raw: String) throws -> Date {
            guard raw.count == 19, let date = formatter.date(from: raw), formatter.string(from: date) == raw else {
                throw AppError.message(
                    "A valid date and start time are required. Ask for missing or conflicting details.")
            }
            return date
        }
        let start = try parse(draft.start)
        let end: Date
        if let explicit = draft.end, !explicit.isEmpty {
            end = try parse(explicit)
        } else if allDay {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = hostTimeZone
            end = calendar.date(byAdding: .day, value: 1, to: start)!
        } else {
            throw AppError.message("The end time is missing. Ask the user instead of guessing a duration.")
        }
        guard end > start else { throw AppError.message("Event end must be after its start.") }
        if allDay && (!draft.start.hasSuffix("T00:00:00") || !(draft.end ?? "T00:00:00").hasSuffix("T00:00:00")) {
            throw AppError.message("All-day events must use midnight date boundaries.")
        }
        let link = draft.url ?? ""
        guard link.isEmpty || SessionStore.validURL(link) else {
            throw AppError.message("Calendar links must be HTTP or HTTPS.")
        }
        var notes = draft.notes ?? ""
        notes += "\nTime zone: \(zone.identifier)."
        formatter.timeZone = hostTimeZone
        return PreparedCalendarEvent(
            calendar: calendar, title: draft.title, start: formatter.string(from: start),
            end: formatter.string(from: end), location: draft.location ?? "", notes: notes, url: link, allDay: allDay,
            sourceTimeZone: zone.identifier)
    }
    static func confirmation(_ event: [String: Any], hostTimeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = hostTimeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let start = formatter.date(from: event["start"] as? String ?? "")
        let end = formatter.date(from: event["end"] as? String ?? "")
        formatter.timeZone = event["allDay"] as? Bool == true ? hostTimeZone : (TimeZone(identifier: event["sourceTimeZone"] as? String ?? "") ?? hostTimeZone)
        formatter.dateFormat = event["allDay"] as? Bool == true ? "MMM d" : "MMM d, HH:mm"
        var time = start.map { formatter.string(from: $0) } ?? ""
        if event["allDay"] as? Bool != true, let end {
            formatter.dateFormat = "HH:mm"
            time += "–" + formatter.string(from: end)
        }
        let prefix = event["status"] as? String == "exists" ? "Already in" : "Added to"
        let location = event["location"] as? String ?? ""
        var reply =
            "\(prefix) \(event["calendar"] as? String ?? "Calendar"): \(event["title"] as? String ?? "Event"), \(time)"
        if !location.isEmpty { reply += ", " + location }
        return reply
    }
    static func cardState(_ event: [String: Any], hostTimeZone: TimeZone = .current) -> [String: String]? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        formatter.timeZone = hostTimeZone
        guard let start = formatter.date(from: event["start"] as? String ?? "") else { return nil }
        let end = formatter.date(from: event["end"] as? String ?? "").flatMap { $0 > start ? $0 : nil }
        let allDay = event["allDay"] as? Bool == true
        let zone = allDay ? hostTimeZone : TimeZone(identifier: event["sourceTimeZone"] as? String ?? "") ?? hostTimeZone
        func text(_ date: Date, _ pattern: String, in timeZone: TimeZone) -> String {
            formatter.timeZone = timeZone
            formatter.dateFormat = pattern
            return formatter.string(from: date)
        }
        func range(in timeZone: TimeZone) -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let first = text(start, "HH:mm", in: timeZone)
            guard let end else { return first }
            let pattern = calendar.isDate(start, inSameDayAs: end) ? "HH:mm" : "MMM d, HH:mm"
            return first + "–" + text(end, pattern, in: timeZone)
        }
        func zoneName(_ timeZone: TimeZone) -> String {
            (timeZone.identifier.split(separator: "/").last.map(String.init) ?? timeZone.identifier)
                .replacingOccurrences(of: "_", with: " ") + " time"
        }
        var state = [
            "eventDate": text(start, "EEE, MMM d, yyyy", in: zone),
            "eventLocation": event["location"] as? String ?? "",
            "eventZone": "", "eventDuration": "", "eventLocal": "",
            "eventGlance": text(start, "MMM d", in: hostTimeZone),
        ]
        if allDay {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = hostTimeZone
            state["eventTime"] = "All day"
            if let end, let last = calendar.date(byAdding: .day, value: -1, to: end),
                !calendar.isDate(start, inSameDayAs: last) {
                state["eventTime"] = "All day through " + text(last, "MMM d", in: hostTimeZone)
            }
            return state
        }

        state["eventTime"] = range(in: zone)
        state["eventZone"] = zoneName(zone)
        state["eventGlance"] = text(start, "MMM d, HH:mm", in: hostTimeZone)
        if let end {
            state["eventDuration"] = Duration.seconds(end.timeIntervalSince(start))
                .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow)
                    .locale(Locale(identifier: "en_US")))
        }
        if [start, end ?? start].contains(where: { zone.secondsFromGMT(for: $0) != hostTimeZone.secondsFromGMT(for: $0) }) {
            state["eventLocal"] = text(start, "MMM d", in: hostTimeZone) + ", " + range(in: hostTimeZone)
                + ", " + zoneName(hostTimeZone)
        }
        return state
    }
    func run(_ arguments: [String]) async throws -> String {
        #if DEBUG
            if let runnerOverride { return try await runnerOverride(arguments) }
        #endif
        return try await withCheckedThrowingContinuation { continuation in
            Self.nativeQueue.async {
                do {
                    continuation.resume(
                        returning: try CalendarNativeTransport.run(arguments))
                } catch {
                    let status = (error as NSError).code
                    if status == -1712, arguments.first == "create" {
                        continuation.resume(
                            throwing: AppError.message(
                                "Calendar did not confirm in time. The event may have been created; check Calendar before retrying."
                            ))
                    } else {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }
    nonisolated private static let nativeQueue = DispatchQueue(label: "app.orvlet.calendar", qos: .userInitiated)
    func create(_ draft: CalendarDraft, scope: UUID, shouldProceed: () -> Bool = { true }) async throws -> [String: Any] {
        let calendarData = Data(try await run(["list"]).utf8)
        guard let calendars = try JSONSerialization.jsonObject(with: calendarData) as? [[String: Any]] else {
            throw AppError.message("Calendar list could not be read.")
        }
        let writable = calendars.filter { $0["writable"] as? Bool == true }.compactMap { $0["name"] as? String }
        guard let name = draft.calendar, writable.filter({ $0 == name }).count == 1 else {
            let names = writable.filter { candidate in
                JevRequestTriage.eligible(candidate) && writable.filter { $0 == candidate }.count == 1
            }
            return ToolConflict.observation("destination_required", ["writableCalendars": names])
        }
        let event = try Self.prepare(draft, calendar: name)
        guard let found = try JSONSerialization.jsonObject(with: Data(try await run(["find", name, event.start]).utf8))
            as? [[String: Any]] else { throw AppError.message("Calendar observations could not be verified.") }
        try Task.checkCancellation()
        guard shouldProceed() else { throw CancellationError() }
        let version = try ToolConflict.version(found)
        let conflict = try ToolConflict(scope: scope, operation: event.arguments, version: version)
        let separate = conflict.choice("createSeparate")
        if !found.isEmpty || draft.resolution != nil {
            var candidates = [[String: Any]]()
            for row in found {
                guard let uid = row["uid"] as? String, !uid.isEmpty else { throw PipelineFailure.targetUnavailable }
                let reuse = conflict.choice("reuse", object: uid)
                if draft.resolution == reuse {
                    return try await confirmed(name, uid: uid, status: "exists", event: event, expected: row)
                }
                var info: [String: Any] = ["reuse": reuse]
                for field in ["title", "start", "end", "location"] {
                    if let text = row[field] as? String, JevRequestTriage.eligible(text) { info[field] = text }
                }
                candidates.append(info)
            }
            if draft.resolution != separate {
                return ToolConflict.observation("conflict", ["existing": candidates, "createSeparate": separate])
            }
        }
        try Task.checkCancellation()
        guard shouldProceed() else {
            throw AppError.message("New user instructions superseded this calendar write. Nothing was added.")
        }
        try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
        let files =
            (try? FileManager.default.contentsOfDirectory(at: journalDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "pending" {
            if let data = try? Data(contentsOf: file),
                let previous = try? JSONDecoder().decode(PreparedCalendarEvent.self, from: data),
                previous.calendar == event.calendar && previous.start == event.start
            {
                throw EffectUnconfirmed()
            }
        }
        let journal = journalDirectory.appendingPathComponent(UUID().uuidString + ".pending")
        try JSONEncoder().encode(event).write(to: journal, options: .atomic)
        ToolExecutionScope.current?.effectStarted = true
        let result: [String: Any]
        do {
            let response = try await run(event.arguments + [version])
            result = try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any] ?? [:]
        } catch let error as CalendarSnapshotChanged {
            ToolExecutionScope.current?.effectStarted = false
            try FileManager.default.removeItem(at: journal)
            throw error
        }
        guard let uid = result["uid"] as? String else {
            throw AppError.message("Calendar did not return an event ID. Check Calendar before retrying.")
        }
        let verified = try await confirmed(
            name, uid: uid, status: result["status"] as? String ?? "created", event: event)
        try JSONSerialization.data(withJSONObject: verified, options: .prettyPrinted).write(
            to: journal.appendingPathExtension("confirmed.json"), options: .atomic)
        try FileManager.default.removeItem(at: journal)
        return verified
    }
    private func confirmed(_ name: String, uid: String, status: String, event: PreparedCalendarEvent, expected: [String: Any]? = nil) async throws
        -> [String: Any]
    {
        var read: [String: Any] = try await EffectConfirmation.observe(seconds: 5, interval: .milliseconds(400)) { [self] in
            let data = Data(try await run(["read", name, uid]).utf8)
            guard let read = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                read["uid"] as? String == uid, read["start"] as? String == event.start else { return nil }
            if let expected {
                let fields = ["uid", "calendar", "title", "start", "end", "location", "allDay", "notes", "url"]
                guard NSDictionary(dictionary: read.filter { fields.contains($0.key) })
                    .isEqual(to: expected.filter { fields.contains($0.key) }) else { throw CalendarSnapshotChanged() }
            } else {
                guard read["title"] as? String == event.title, read["end"] as? String == event.end,
                    read["location"] as? String == event.location, read["notes"] as? String == event.notes,
                    read["allDay"] as? Bool == event.allDay, read["url"] as? String == event.url else { return nil }
            }
            return read
        }
        read["status"] = status
        read["verified"] = true
        read["sourceTimeZone"] = event.sourceTimeZone
        read["hostTimeZone"] = TimeZone.current.identifier
        return read
    }
}
