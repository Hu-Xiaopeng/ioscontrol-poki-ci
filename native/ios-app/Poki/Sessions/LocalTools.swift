import Foundation
import PokiCore
import EventKit
import Contacts
import CoreLocation
import MediaPlayer
import Network
import UIKit
import UniformTypeIdentifiers
import UserNotifications

/// L0 tools: things Poki can do without reading the screen, unlocking the phone, or asking a model.
/// They are registered as MCP tools, so the Huawei app (or any MCP client) can call them directly.
///
/// Every tool answers with one compact JSON object. `ok` is false on failure and `error` says why;
/// `summary` is the sentence the phone can read aloud.
enum LocalTools {
    static let all: [HostTool] = [
        deviceInfo, appList, calendarQuery, calendarCreate, calendarUpdate, calendarDelete,
        reminderCreate,
        reminderList, reminderComplete, reminderUpdate, reminderDelete,
        contactSearch, contactsCreate, contactsUpdate,
        musicNowPlaying, musicControl, musicPlay,
        weatherNow, notify, notifyList, notifyCancel, fileList, fileRead, fileWrite,
        clipboardGet, clipboardSet
    ]

    // MARK: device_info

    private static let deviceInfo = HostTool(
        name: "device_info",
        description: "Read this iPhone's model, iOS version, battery, storage, low power mode, thermal state, screen brightness, locale and time zone. No permission and no screen read.",
        schemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
    ) { _, _, _ in
        UIDevice.current.isBatteryMonitoringEnabled = true
        let battery = UIDevice.current.batteryLevel < 0 ? nil : Int((UIDevice.current.batteryLevel * 100).rounded())
        let network = await networkType()
        var storage: [String: Any] = [:]
        if let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) {
            if let total = values.volumeTotalCapacity { storage["total_gb"] = Int((Double(total) / 1_073_741_824).rounded()) }
            if let free = values.volumeAvailableCapacityForImportantUsage { storage["free_gb"] = Int((Double(free) / 1_073_741_824).rounded()) }
        }
        let tz = TimeZone.current
        let obj: [String: Any] = [
            "ok": true,
            "kind": "device",
            "name": UIDevice.current.name,
            "model": UIDevice.current.model,
            "system": "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            "battery_percent": battery ?? -1,
            "charging": UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full,
            "low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "thermal_state": thermalName(ProcessInfo.processInfo.thermalState),
            "screen_brightness_percent": Int((UIScreen.main.brightness * 100).rounded()),
            "uptime_hours": Int(ProcessInfo.processInfo.systemUptime / 3600),
            "network": network,
            "locale": Locale.current.identifier,
            "time_zone": tz.identifier,
            "utc_offset_minutes": tz.secondsFromGMT() / 60,
            "storage": storage,
            "summary": "\(UIDevice.current.model)，\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)，电量 \(battery.map { "\($0)%" } ?? "未知")，\(ProcessInfo.processInfo.isLowPowerModeEnabled ? "低电量模式" : "正常模式")，网络 \(network)"
        ]
        return answer(obj)
    }

    // MARK: app_list

    private static let appList = HostTool(
        name: "app_list",
        description: "List installed apps Poki knows on this iPhone, with bundle id and name. The phone's live list is used when it is reachable; otherwise the last list it read is answered with fresh=false. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"limit":{"type":"integer","minimum":1,"maximum":200}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let limit = clamp(int(args["limit"]) ?? 80, 1, 200)
        let inventory = await InstalledApps.shared.list()
        let problem = await MainActor.run { InstalledApps.shared.lastProblem }
        guard let inventory else {
            return failure("this iPhone has not read its app list yet. Open Poki once while its computer is connected (or after Poki's runner has started), then try again",
                           code: "app_list_unavailable")
        }
        let apps = Array(inventory.apps.prefix(limit))
        let rows: [[String: Any]] = apps.map { app in
            var row: [String: Any] = ["id": app.id]
            if let name = app.name, !name.isEmpty { row["name"] = name }
            if let bundle = app.bundleName, !bundle.isEmpty { row["bundle_name"] = bundle }
            if let type = app.type, !type.isEmpty { row["type"] = type }
            return row
        }
        let summary = inventory.fresh
            ? "已读取 \(rows.count) 个 App"
            : "读到最后一次 App 列表（\(rows.count) 个，更新于 \(iso(inventory.readAt))，可能不含刚安装的 App）"
        var payload: [String: Any] = [
            "ok": true, "kind": "apps", "count": rows.count,
            "fresh": inventory.fresh, "source": inventory.fresh ? "phone" : "cache",
            "read_at": iso(inventory.readAt), "apps": rows, "summary": summary
        ]
        if !inventory.fresh, let problem, !problem.isEmpty { payload["problem"] = problem }
        return answer(payload)
    }

    // MARK: clipboard_get

    /// What a clipboard read found. Pure, so the background rule is testable without a pasteboard.
    enum ClipboardRead: Equatable {
        case text(String)
        case unavailable(String)
        case empty
    }

    /// iOS refuses a backgrounded app's pasteboard read and answers nil, which looks exactly like an
    /// empty clipboard. The app's state separates them; a clipboard that says it holds strings but
    /// hands over none is the system refusing the paste as well.
    static func clipboardRead(text: String?, hasStrings: Bool, isActive: Bool) -> ClipboardRead {
        if let text, !text.isEmpty { return .text(text) }
        if !isActive {
            return .unavailable("Poki 不在前台，iOS 不允许读取剪贴板。请在 iPhone 上打开 Poki 后再读取剪贴板")
        }
        if hasStrings {
            return .unavailable("剪贴板里有文字，但 iOS 还没有允许 Poki 粘贴。请在 Poki 里允许粘贴后重试")
        }
        return .empty
    }

    private static let clipboardGet = HostTool(
        name: "clipboard_get",
        description: "Read the iPhone clipboard as text. No screen read and no unlock. iOS may ask the owner to allow pasting the first time.",
        schemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
    ) { _, _, _ in
        let snapshot = await MainActor.run { () -> (active: Bool, text: String?, hasStrings: Bool) in
            let active = UIApplication.shared.applicationState == .active
            // A background read is refused and can show a paste notice, so it is not attempted.
            guard active else { return (false, nil, false) }
            return (true, UIPasteboard.general.string, UIPasteboard.general.hasStrings)
        }
        switch clipboardRead(text: snapshot.text, hasStrings: snapshot.hasStrings, isActive: snapshot.active) {
        case .text(let text):
            return answer([
                "ok": true,
                "kind": "clipboard",
                "text": text,
                "characters": text.count,
                "summary": "剪贴板有 \(text.count) 个字符"
            ])
        case .unavailable(let message):
            return failure(message, code: "clipboard_unavailable")
        case .empty:
            return failure("the clipboard does not contain text")
        }
    }

    // MARK: clipboard_set

    private static let clipboardSet = HostTool(
        name: "clipboard_set",
        description: "Write text to the iPhone clipboard. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"text":{"type":"string","maxLength":20000}},"required":["text"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        guard let text = args["text"] as? String else {
            return failure("text is required")
        }
        UIPasteboard.general.string = text
        return answer([
            "ok": true,
            "kind": "clipboard",
            "characters": text.count,
            "summary": "已写入剪贴板（\(text.count) 个字符）"
        ])
    }

    // MARK: calendar_query

    /// One calendar row as calendar_query answers it, kept apart from EventKit so the de-duplication
    /// rules can be exercised by tests without a calendar store.
    struct CalendarEventRow: Equatable {
        var id: String
        var title: String
        var start: Date
        var end: Date
        var calendar: String
        var location: String
        var allDay: Bool
    }

    /// The window a query covers: the instants it starts and ends at, and the local days those
    /// instants fall in. A one-day query is today only for an all-day event, so tomorrow's all-day
    /// event is not part of it while today's (which began at 00:00, before `now`) still is.
    struct CalendarWindow: Equatable {
        var start: Date
        var end: Date
        var firstDay: Date
        var lastDay: Date
    }

    static func calendarWindow(now: Date, days: Int, calendar: Calendar = .current) -> CalendarWindow {
        let end = calendar.date(byAdding: .day, value: days, to: now) ?? now.addingTimeInterval(Double(days) * 86_400)
        return CalendarWindow(start: now, end: end,
                              firstDay: calendar.startOfDay(for: now),
                              lastDay: calendar.startOfDay(for: end))
    }

    /// An event is in the window when it overlaps it. A timed event is compared as instants; an
    /// all-day event by local days — its end is the next day's midnight, so it covers the window's
    /// first day even when the query starts in the middle of that day.
    static func calendarEventOverlaps(_ row: CalendarEventRow, in window: CalendarWindow, calendar: Calendar = .current) -> Bool {
        if row.allDay {
            return row.end > window.firstDay && calendar.startOfDay(for: row.start) < window.lastDay
        }
        return row.end > window.start && row.start < window.end
    }

    /// EventKit's all-day end is exclusive: the day after the last day. The caller's start and
    /// optional end name local days (an end on the start day still means a one-day event).
    static func allDayBounds(start: Date, end: Date?, calendar: Calendar = .current) -> (start: Date, end: Date) {
        let first = calendar.startOfDay(for: start)
        var last = calendar.startOfDay(for: end ?? start)
        if last <= first { last = calendar.date(byAdding: .day, value: 1, to: first) ?? first.addingTimeInterval(86_400) }
        return (first, last)
    }

    private static func calendarRow(_ event: EKEvent) -> CalendarEventRow {
        CalendarEventRow(
            id: event.eventIdentifier ?? "",
            title: event.title ?? "",
            start: event.startDate,
            end: event.endDate,
            calendar: event.calendar?.title ?? "",
            location: event.location ?? "",
            allDay: event.isAllDay
        )
    }

    /// EventKit can return the same event more than once (one copy per source, or the same row
    /// twice). A repeated non-empty eventIdentifier is dropped; otherwise rows that agree on title,
    /// start, end, all_day and location are the same event and only the first is kept. Different
    /// titles or any different time stay separate, so legal back-to-back or parallel events survive.
    /// When a duplicate pair differs only in how much EventKit filled in, the kept row takes the
    /// other's non-empty id, calendar and location; its position is kept so the answer stays sorted.
    static func dedupeCalendarEvents(_ rows: [CalendarEventRow]) -> (rows: [CalendarEventRow], duplicatesRemoved: Int) {
        func key(_ row: CalendarEventRow) -> String {
            [
                row.title.trimmingCharacters(in: .whitespacesAndNewlines),
                String(row.start.timeIntervalSince1970.bitPattern),
                String(row.end.timeIntervalSince1970.bitPattern),
                row.allDay ? "1" : "0",
                row.location.trimmingCharacters(in: .whitespacesAndNewlines)
            ].joined(separator: "\u{1F}")
        }
        var kept: [CalendarEventRow] = []
        var keptByKey: [String: Int] = [:]
        var seenIDs: Set<String> = []
        var removed = 0
        for row in rows {
            if !row.id.isEmpty, !seenIDs.insert(row.id).inserted {
                removed += 1
                continue
            }
            let field = key(row)
            if let existing = keptByKey[field] {
                removed += 1
                var keeper = kept[existing]
                if keeper.id.isEmpty, !row.id.isEmpty {
                    keeper.id = row.id
                    seenIDs.insert(row.id)
                }
                if keeper.calendar.isEmpty { keeper.calendar = row.calendar }
                if keeper.location.isEmpty { keeper.location = row.location }
                kept[existing] = keeper
                continue
            }
            keptByKey[field] = kept.count
            kept.append(row)
        }
        return (kept, removed)
    }

    private static let calendarQuery = HostTool(
        name: "calendar_query",
        description: "List calendar events in the next N days (default 7, max 60). No screen read and no unlock. Answers with title, start, end, calendar and location; identical events EventKit returns twice are collapsed and duplicates_removed says how many were dropped.",
        schemaJSON: #"{"type":"object","properties":{"days":{"type":"integer","minimum":1,"maximum":60},"limit":{"type":"integer","minimum":1,"maximum":50}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let days = clamp(int(args["days"]) ?? 7, 1, 60)
        let limit = clamp(int(args["limit"]) ?? 15, 1, 50)
        let store = EKEventStore()
        guard await eventAccess(store) else { return failure("calendar access denied: allow Poki to see the calendar in iPhone Settings") }
        let window = calendarWindow(now: Date(), days: days)
        // Fetch from the day before the window: an all-day event that started at midnight today (or
        // yesterday, when it spans today) must be a candidate before the overlap test decides.
        let fetchStart = Calendar.current.date(byAdding: .day, value: -1, to: window.firstDay)
            ?? window.start.addingTimeInterval(-86_400)
        let predicate = store.predicateForEvents(withStart: fetchStart, end: window.end, calendars: nil)
        let fetched = store.events(matching: predicate).map(calendarRow).filter {
            calendarEventOverlaps($0, in: window)
        }.sorted { left, right in
            if left.start != right.start { return left.start < right.start }
            if left.title != right.title { return left.title < right.title }
            return left.id < right.id
        }
        let deduped = dedupeCalendarEvents(fetched)
        let rows: [[String: Any]] = deduped.rows.prefix(limit).map { event in
            [
                "id": event.id,
                "title": event.title,
                "start": iso(event.start),
                "end": iso(event.end),
                "calendar": event.calendar,
                "location": event.location,
                "all_day": event.allDay
            ]
        }
        let dedupeNote = deduped.duplicatesRemoved > 0 ? "，已去除 \(deduped.duplicatesRemoved) 个重复日程" : ""
        let firstWhen = deduped.rows.first.map { whenText($0.start, allDay: $0.allDay) } ?? ""
        let summary = rows.isEmpty
            ? "未来 \(days) 天没有日程"
            : "未来 \(days) 天有 \(rows.count) 个日程\(dedupeNote)，最近的是 \(rows[0]["title"] as? String ?? "") \(firstWhen)"
        return answer([
            "ok": true, "kind": "calendar", "count": rows.count,
            "raw_count": fetched.count, "duplicates_removed": deduped.duplicatesRemoved,
            "events": rows, "summary": summary
        ])
    }

    // MARK: calendar_create

    private static let calendarCreate = HostTool(
        name: "calendar_create",
        description: "Create a calendar event. start is ISO 8601 (or yyyy-MM-dd HH:mm); minutes defaults to 60. all_day makes it an all-day event over the local day of start (end, when given, names the last day). No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"title":{"type":"string"},"start":{"type":"string"},"end":{"type":"string"},"minutes":{"type":"integer","minimum":1,"maximum":1440},"all_day":{"type":"boolean"},"notes":{"type":"string"},"location":{"type":"string"}},"required":["title","start"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        guard let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return failure("title is empty")
        }
        guard let start = parseDate(args["start"] as? String) else {
            return failure("start is not a date; send ISO 8601, for example 2026-12-01T10:00:00+08:00")
        }
        let minutes = clamp(int(args["minutes"]) ?? 60, 1, 1440)
        let allDay = bool(args["all_day"]) ?? false
        let endText = (args["end"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let end: Date? = endText.isEmpty ? nil : parseDate(endText)
        if !endText.isEmpty, end == nil { return failure("end is not a date; send ISO 8601") }
        let store = EKEventStore()
        guard await eventAccess(store) else { return failure("calendar access denied: allow Poki to see the calendar in iPhone Settings") }
        guard let calendar = store.defaultCalendarForNewEvents else { return failure("no writable calendar on this iPhone") }
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = title
        event.isAllDay = allDay
        if allDay {
            if let end, end < start { return failure("end is before start") }
            let bounds = allDayBounds(start: start, end: end)
            event.startDate = bounds.start
            event.endDate = bounds.end
        } else if let end {
            guard end > start else { return failure("end must be after start") }
            event.startDate = start
            event.endDate = end
        } else {
            event.startDate = start
            event.endDate = start.addingTimeInterval(Double(minutes) * 60)
        }
        if let notes = args["notes"] as? String, !notes.isEmpty { event.notes = notes }
        if let location = args["location"] as? String, !location.isEmpty { event.location = location }
        do {
            try store.save(event, span: .thisEvent, commit: true)
        } catch {
            return failure("could not save the event: \(error.localizedDescription)")
        }
        return answer([
            "ok": true, "kind": "calendar", "id": event.eventIdentifier ?? "",
            "title": title, "start": iso(event.startDate), "end": iso(event.endDate),
            "all_day": event.isAllDay, "calendar": calendar.title,
            "summary": "已加入日历：\(title)，\(whenText(event.startDate, allDay: event.isAllDay))"
        ])
    }

    // MARK: calendar_update

    private static let calendarUpdate = HostTool(
        name: "calendar_update",
        description: "Update a calendar event by id from calendar_query, or by match title within the next 60 days. Send only the fields that change; all_day switches an event to or from an all-day event. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"match":{"type":"string"},"title":{"type":"string"},"start":{"type":"string"},"end":{"type":"string"},"minutes":{"type":"integer","minimum":1,"maximum":1440},"all_day":{"type":"boolean"},"notes":{"type":"string"},"location":{"type":"string"}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let id = ((args["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let match = ((args["match"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty || !match.isEmpty else { return failure("id or match is required") }
        let store = EKEventStore()
        guard await eventAccess(store) else {
            return failure("calendar access denied: allow Poki to see the calendar in iPhone Settings")
        }
        let event: EKEvent
        if !id.isEmpty {
            guard let found = store.event(withIdentifier: id) else {
                return failure("no calendar event with that id")
            }
            event = found
        } else {
            let matches = matchingEvents(store, title: match)
            if matches.isEmpty { return failure("no calendar event matches \"\(match)\"") }
            if matches.count > 1 {
                return failure("multiple events match \"\(match)\": \(eventCandidates(matches)); use an id")
            }
            event = matches[0]
        }
        if let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            event.title = title
        }
        if let allDay = bool(args["all_day"]) { event.isAllDay = allDay }
        let endText = (args["end"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let end: Date? = endText.isEmpty ? nil : parseDate(endText)
        if !endText.isEmpty, end == nil { return failure("end is not a date; send ISO 8601") }
        if event.isAllDay {
            let start = (args["start"] as? String).flatMap { parseDate($0) } ?? event.startDate ?? Date()
            let bounds = allDayBounds(start: start, end: end)
            event.startDate = bounds.start
            event.endDate = bounds.end
        } else if let startText = args["start"] as? String, !startText.isEmpty {
            guard let start = parseDate(startText) else {
                return failure("start is not a date; send ISO 8601")
            }
            let minutes = clamp(int(args["minutes"]) ?? Int(event.endDate.timeIntervalSince(event.startDate) / 60), 1, 1440)
            event.startDate = start
            event.endDate = start.addingTimeInterval(Double(minutes) * 60)
        } else if let end {
            guard end > event.startDate else { return failure("end must be after start") }
            event.endDate = end
        } else if let minutes = int(args["minutes"]) {
            event.endDate = event.startDate.addingTimeInterval(Double(clamp(minutes, 1, 1440)) * 60)
        }
        if let notes = args["notes"] as? String { event.notes = notes }
        if let location = args["location"] as? String { event.location = location }
        do {
            try store.save(event, span: .thisEvent, commit: true)
        } catch {
            return failure("could not update the event: \(error.localizedDescription)")
        }
        return answer([
            "ok": true, "kind": "calendar", "id": event.eventIdentifier ?? id,
            "title": event.title ?? "", "start": iso(event.startDate), "end": iso(event.endDate),
            "all_day": event.isAllDay,
            "summary": "已更新日程：\(event.title ?? "")，\(whenText(event.startDate, allDay: event.isAllDay))"
        ])
    }

    // MARK: calendar_delete

    private static let calendarDelete = HostTool(
        name: "calendar_delete",
        description: "Delete one calendar event by id from calendar_query, or by match title within the next 60 days. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"match":{"type":"string"}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let id = ((args["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let match = ((args["match"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty || !match.isEmpty else { return failure("id or match is required") }
        let store = EKEventStore()
        guard await eventAccess(store) else {
            return failure("calendar access denied: allow Poki to see the calendar in iPhone Settings")
        }
        let event: EKEvent
        if !id.isEmpty {
            guard let found = store.event(withIdentifier: id) else {
                return failure("no calendar event with that id")
            }
            event = found
        } else {
            let matches = matchingEvents(store, title: match)
            if matches.isEmpty { return failure("no calendar event matches \"\(match)\"") }
            if matches.count > 1 {
                return failure("multiple events match \"\(match)\": \(eventCandidates(matches)); use an id")
            }
            event = matches[0]
        }
        let title = event.title ?? ""
        let start = event.startDate ?? Date()
        let allDay = event.isAllDay
        do {
            try store.remove(event, span: .thisEvent, commit: true)
        } catch {
            return failure("could not delete the event: \(error.localizedDescription)")
        }
        return answer([
            "ok": true, "kind": "calendar", "id": event.eventIdentifier ?? id,
            "title": title, "all_day": allDay,
            "summary": "已删除日程：\(title)，\(whenText(start, allDay: allDay))"
        ])
    }

    // MARK: reminder_create

    private static let reminderCreate = HostTool(
        name: "reminder_create",
        description: "Create a reminder. due is optional ISO 8601; list is the reminder list name. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"title":{"type":"string"},"due":{"type":"string"},"notes":{"type":"string"},"list":{"type":"string"}},"required":["title"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        guard let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return failure("title is empty")
        }
        let store = EKEventStore()
        guard await reminderAccess(store) else { return failure("reminders access denied: allow Poki to see reminders in iPhone Settings") }
        var calendar: EKCalendar?
        if let name = args["list"] as? String, !name.isEmpty {
            calendar = store.calendars(for: .reminder).first { $0.title == name }
        }
        guard let target = calendar ?? store.defaultCalendarForNewReminders() else {
            return failure("no writable reminders list on this iPhone")
        }
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = target
        reminder.title = title
        if let notes = args["notes"] as? String, !notes.isEmpty { reminder.notes = notes }
        var dueText = ""
        if let due = parseDate(args["due"] as? String) {
            reminder.dueDateComponents = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute], from: due
            )
            dueText = "，\(human(due))"
        }
        do {
            try store.save(reminder, commit: true)
        } catch {
            return failure("could not save the reminder: \(error.localizedDescription)")
        }
        return answer([
            "ok": true, "kind": "reminder", "id": reminder.calendarItemIdentifier,
            "title": title, "list": target.title,
            "summary": "已建提醒：\(title)\(dueText)"
        ])
    }

    // MARK: reminder_list

    private static let reminderList = HostTool(
        name: "reminder_list",
        description: "List reminders due in the next N days (default 7, max 60), including overdue incomplete ones. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"days":{"type":"integer","minimum":1,"maximum":60},"include_completed":{"type":"boolean"},"limit":{"type":"integer","minimum":1,"maximum":100}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let days = clamp(int(args["days"]) ?? 7, 1, 60)
        let limit = clamp(int(args["limit"]) ?? 30, 1, 100)
        let includeCompleted = (args["include_completed"] as? Bool) ?? false
        let store = EKEventStore()
        guard await reminderAccess(store) else {
            return failure("reminders access denied: allow Poki to see reminders in iPhone Settings")
        }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date())
        let end = calendar.date(byAdding: .day, value: days, to: start) ?? start.addingTimeInterval(Double(days) * 86400)
        let fetched = await fetchReminders(store, predicate: store.predicateForReminders(in: nil))
        let matching = fetched.filter { reminder in
            if reminder.isCompleted && !includeCompleted { return false }
            guard let due = dueDate(reminder) else { return false }
            return due < end && (due >= start || !reminder.isCompleted)
        }.sorted { (dueDate($0) ?? .distantFuture) < (dueDate($1) ?? .distantFuture) }
        let rows: [[String: Any]] = matching.prefix(limit).map { reminder in
            var row: [String: Any] = [
                "id": reminder.calendarItemIdentifier,
                "title": reminder.title ?? "",
                "list": reminder.calendar?.title ?? "",
                "completed": reminder.isCompleted
            ]
            if let due = dueDate(reminder) { row["due"] = iso(due) }
            if let notes = reminder.notes, !notes.isEmpty { row["notes"] = notes }
            return row
        }
        let summary = rows.isEmpty
            ? "未来 \(days) 天没有待办提醒"
            : "未来 \(days) 天有 \(rows.count) 条提醒，最近的是 \(rows[0]["title"] as? String ?? "")"
        return answer([
            "ok": true, "kind": "reminders", "count": rows.count,
            "reminders": rows, "summary": summary
        ])
    }

    // MARK: reminder_complete

    private static let reminderComplete = HostTool(
        name: "reminder_complete",
        description: "Mark one reminder as completed by id or exact title. Use reminder_list first when the title is ambiguous. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"title":{"type":"string"}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let id = ((args["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = ((args["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty || !title.isEmpty else {
            return failure("id or title is required")
        }
        let store = EKEventStore()
        guard await reminderAccess(store) else {
            return failure("reminders access denied: allow Poki to see reminders in iPhone Settings")
        }
        let fetched = await fetchReminders(store, predicate: store.predicateForReminders(in: nil))
        let candidates = fetched.filter { reminder in
            if reminder.isCompleted { return false }
            if !id.isEmpty { return reminder.calendarItemIdentifier == id }
            return (reminder.title ?? "").caseInsensitiveCompare(title) == .orderedSame
        }
        if candidates.isEmpty {
            return failure(id.isEmpty ? "no open reminder titled \(title)" : "no open reminder with that id")
        }
        if candidates.count > 1 {
            let names = candidates.prefix(5).map { "\($0.title ?? "") (\($0.calendar?.title ?? ""))" }.joined(separator: "、")
            return failure("more than one reminder matches; use id: \(names)")
        }
        let reminder = candidates[0]
        reminder.isCompleted = true
        do {
            try store.save(reminder, commit: true)
        } catch {
            return failure("could not complete the reminder: \(error.localizedDescription)")
        }
        return answer([
            "ok": true, "kind": "reminder", "id": reminder.calendarItemIdentifier,
            "title": reminder.title ?? "",
            "summary": "已完成提醒：\(reminder.title ?? "")"
        ])
    }

    // MARK: reminder_update

    private static let reminderUpdate = HostTool(
        name: "reminder_update",
        description: "Update an open reminder by id or exact title. due replaces the due date; an empty due clears it. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"match":{"type":"string"},"title":{"type":"string"},"due":{"type":"string"},"notes":{"type":"string"}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let id = ((args["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let match = ((args["match"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty || !match.isEmpty else { return failure("id or match is required") }
        let store = EKEventStore()
        guard await reminderAccess(store) else {
            return failure("reminders access denied: allow Poki to see reminders in iPhone Settings")
        }
        let fetched = await fetchReminders(store, predicate: store.predicateForReminders(in: nil))
        let candidates = fetched.filter { reminder in
            if !id.isEmpty { return reminder.calendarItemIdentifier == id }
            return (reminder.title ?? "").caseInsensitiveCompare(match) == .orderedSame
        }
        if candidates.isEmpty { return failure(id.isEmpty ? "no reminder titled \(match)" : "no reminder with that id") }
        if candidates.count > 1 {
            return failure("more than one reminder matches; use id: " +
                candidates.prefix(5).map { "\($0.title ?? "") (\($0.calendar?.title ?? ""))" }.joined(separator: "、"))
        }
        let reminder = candidates[0]
        if let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            reminder.title = title
        }
        if let dueText = args["due"] as? String {
            let trimmed = dueText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                reminder.dueDateComponents = nil
            } else if let due = parseDate(trimmed) {
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: due
                )
            } else {
                return failure("due is not a date; send ISO 8601 or clear it")
            }
        }
        if let notes = args["notes"] as? String { reminder.notes = notes }
        do {
            try store.save(reminder, commit: true)
        } catch {
            return failure("could not update the reminder: \(error.localizedDescription)")
        }
        return answer([
            "ok": true, "kind": "reminder", "id": reminder.calendarItemIdentifier,
            "title": reminder.title ?? "",
            "summary": "已更新提醒：\(reminder.title ?? "")"
        ])
    }

    // MARK: reminder_delete

    private static let reminderDelete = HostTool(
        name: "reminder_delete",
        description: "Delete one reminder by id or exact title. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"match":{"type":"string"}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let id = ((args["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let match = ((args["match"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty || !match.isEmpty else { return failure("id or match is required") }
        let store = EKEventStore()
        guard await reminderAccess(store) else {
            return failure("reminders access denied: allow Poki to see reminders in iPhone Settings")
        }
        let fetched = await fetchReminders(store, predicate: store.predicateForReminders(in: nil))
        let candidates = fetched.filter { reminder in
            if !id.isEmpty { return reminder.calendarItemIdentifier == id }
            return (reminder.title ?? "").caseInsensitiveCompare(match) == .orderedSame
        }
        if candidates.isEmpty { return failure(id.isEmpty ? "no reminder titled \(match)" : "no reminder with that id") }
        if candidates.count > 1 {
            return failure("more than one reminder matches; use id: " +
                candidates.prefix(5).map { "\($0.title ?? "") (\($0.calendar?.title ?? ""))" }.joined(separator: "、"))
        }
        let reminder = candidates[0]
        let title = reminder.title ?? ""
        do {
            try store.remove(reminder, commit: true)
        } catch {
            return failure("could not delete the reminder: \(error.localizedDescription)")
        }
        return answer([
            "ok": true, "kind": "reminder", "id": reminder.calendarItemIdentifier,
            "title": title, "summary": "已删除提醒：\(title)"
        ])
    }

    // MARK: contact_search

    private static let contactSearch = HostTool(
        name: "contact_search",
        description: "Search contacts by name or phone number and return phone numbers and emails. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"query":{"type":"string"},"limit":{"type":"integer","minimum":1,"maximum":20}},"required":["query"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        guard let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return failure("query is empty")
        }
        let limit = clamp(int(args["limit"]) ?? 5, 1, 20)
        let store = CNContactStore()
        guard await contactsAccess(store) else { return failure("contacts access denied: allow Poki to see contacts in iPhone Settings") }
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor
        ]
        var predicate = CNContact.predicateForContacts(matchingName: query)
        if query.rangeOfCharacter(from: CharacterSet.decimalDigits) != nil {
            predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: query))
        }
        let contacts: [CNContact]
        do {
            contacts = try store.unifiedContacts(matching: predicate, keysToFetch: keys)
        } catch {
            return failure("could not read contacts: \(error.localizedDescription)")
        }
        let rows: [[String: Any]] = contacts.prefix(limit).map { contact in
            let name = [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            return [
                "id": contact.identifier,
                "name": name.isEmpty ? contact.organizationName : name,
                "phones": contact.phoneNumbers.map { $0.value.stringValue },
                "emails": contact.emailAddresses.map { $0.value as String }
            ]
        }
        let summary: String
        if rows.isEmpty {
            summary = "通讯录里没找到 \(query)"
        } else {
            let first = rows[0]
            let phones = (first["phones"] as? [String] ?? []).joined(separator: "、")
            summary = "\(first["name"] as? String ?? query) 的电话是 \(phones.isEmpty ? "未填写" : phones)"
        }
        return answer(["ok": true, "kind": "contacts", "count": rows.count, "contacts": rows, "summary": summary])
    }

    // MARK: contacts_create

    private static let contactsCreate = HostTool(
        name: "contacts_create",
        description: "Create a contact with a name, organization, phone or email. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"given_name":{"type":"string"},"family_name":{"type":"string"},"organization":{"type":"string"},"phone":{"type":"string"},"email":{"type":"string"}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let given = ((args["given_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let family = ((args["family_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let organization = ((args["organization"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let phone = ((args["phone"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let email = ((args["email"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !given.isEmpty || !family.isEmpty || !organization.isEmpty || !phone.isEmpty || !email.isEmpty else {
            return failure("give at least a name, organization, phone or email")
        }
        let store = CNContactStore()
        guard await contactsAccess(store) else {
            return failure("contacts access denied: allow Poki to see contacts in iPhone Settings")
        }
        let contact = CNMutableContact()
        contact.givenName = given
        contact.familyName = family
        contact.organizationName = organization
        if !phone.isEmpty {
            contact.phoneNumbers = [
                CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone))
            ]
        }
        if !email.isEmpty {
            contact.emailAddresses = [
                CNLabeledValue(label: CNLabelWork, value: email as NSString)
            ]
        }
        let request = CNSaveRequest()
        request.add(contact, toContainerWithIdentifier: nil)
        do {
            try store.execute(request)
        } catch {
            return failure("could not create the contact: \(error.localizedDescription)")
        }
        let display = [given, family].filter { !$0.isEmpty }.joined(separator: " ")
        let name = display.isEmpty ? organization : display
        return answer([
            "ok": true, "kind": "contact", "id": contact.identifier,
            "name": name, "phone": phone, "email": email,
            "summary": "已新建联系人：\(name)"
        ])
    }

    // MARK: contacts_update

    private static let contactsUpdate = HostTool(
        name: "contacts_update",
        description: "Update an existing contact by id from contact_search, or by match name. Send only the fields that change; an empty phone or email clears it. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"match":{"type":"string"},"given_name":{"type":"string"},"family_name":{"type":"string"},"organization":{"type":"string"},"phone":{"type":"string"},"email":{"type":"string"}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let id = ((args["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let match = ((args["match"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty || !match.isEmpty else { return failure("id or match is required") }
        let store = CNContactStore()
        guard await contactsAccess(store) else {
            return failure("contacts access denied: allow Poki to see contacts in iPhone Settings")
        }
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor
        ]
        let existing: CNContact
        if !id.isEmpty {
            do {
                existing = try store.unifiedContact(withIdentifier: id, keysToFetch: keys)
            } catch {
                return failure("contact not found: \(error.localizedDescription)")
            }
        } else {
            let matches: [CNContact]
            do {
                matches = try store.unifiedContacts(
                    matching: CNContact.predicateForContacts(matchingName: match),
                    keysToFetch: keys
                )
            } catch {
                return failure("could not read contacts: \(error.localizedDescription)")
            }
            if matches.isEmpty { return failure("no contact matches \"\(match)\"") }
            if matches.count > 1 {
                let candidates = matches.prefix(5).map { candidate -> String in
                    let name = [candidate.givenName, candidate.familyName]
                        .filter { !$0.isEmpty }.joined(separator: " ")
                    let phones = candidate.phoneNumbers.map { $0.value.stringValue }.joined(separator: "、")
                    return name + (phones.isEmpty ? "" : " (\(phones))")
                }.joined(separator: "、")
                return failure("multiple contacts match \"\(match)\": \(candidates); use an id")
            }
            existing = matches[0]
        }
        guard let contact = existing.mutableCopy() as? CNMutableContact else {
            return failure("could not edit this contact")
        }
        if let given = args["given_name"] as? String { contact.givenName = given }
        if let family = args["family_name"] as? String { contact.familyName = family }
        if let organization = args["organization"] as? String { contact.organizationName = organization }
        if let phone = args["phone"] as? String {
            let value = phone.trimmingCharacters(in: .whitespacesAndNewlines)
            contact.phoneNumbers = value.isEmpty ? [] : [
                CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: value))
            ]
        }
        if let email = args["email"] as? String {
            let value = email.trimmingCharacters(in: .whitespacesAndNewlines)
            contact.emailAddresses = value.isEmpty ? [] : [
                CNLabeledValue(label: CNLabelWork, value: value as NSString)
            ]
        }
        let request = CNSaveRequest()
        request.update(contact)
        do {
            try store.execute(request)
        } catch {
            return failure("could not update the contact: \(error.localizedDescription)")
        }
        let display = [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        let name = display.isEmpty ? contact.organizationName : display
        return answer([
            "ok": true, "kind": "contact", "id": existing.identifier,
            "name": name,
            "summary": "已更新联系人：\(name)"
        ])
    }

    // MARK: music_now_playing

    private static let musicNowPlaying = HostTool(
        name: "music_now_playing",
        description: "Read the iPhone Music app's current track, artist, album, elapsed time and playback state. May ask for media library access. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
    ) { _, _, _ in
        guard await musicAccess() else {
            return failure("music access denied: allow Poki to access Apple Music in iPhone Settings")
        }
        let info = await MainActor.run { () -> [String: Any] in
            let player = MPMusicPlayerController.systemMusicPlayer
            var row: [String: Any] = [
                "state": playbackStateName(player.playbackState),
                "position_seconds": Int(player.currentPlaybackTime.rounded())
            ]
            if let item = player.nowPlayingItem {
                row["title"] = item.title ?? ""
                row["artist"] = item.artist ?? ""
                row["album"] = item.albumTitle ?? ""
                row["duration_seconds"] = Int(item.playbackDuration.rounded())
            }
            return row
        }
        let title = info["title"] as? String ?? ""
        let summary = title.isEmpty ? "当前没有正在播放的音乐" : "正在播放：\(title)"
        return answer(["ok": true, "kind": "music", "now_playing": info, "summary": summary])
    }

    // MARK: music_control

    private static let musicControl = HostTool(
        name: "music_control",
        description: "Control the iPhone Music app: play, pause, toggle, next, previous or stop. May ask for media library access. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"action":{"type":"string","enum":["play","pause","toggle","next","previous","stop"]}},"required":["action"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let action = ((args["action"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let labels: [String: String] = [
            "play": "播放", "pause": "暂停", "toggle": "播放/暂停",
            "next": "下一首", "previous": "上一首", "stop": "停止"
        ]
        guard let label = labels[action] else {
            return failure("action must be play, pause, toggle, next, previous or stop")
        }
        guard await musicAccess() else {
            return failure("music access denied: allow Poki to access Apple Music in iPhone Settings")
        }
        await MainActor.run {
            let player = MPMusicPlayerController.systemMusicPlayer
            switch action {
            case "play": player.play()
            case "pause": player.pause()
            case "toggle": player.playbackState == .playing ? player.pause() : player.play()
            case "next": player.skipToNextItem()
            case "previous": player.skipToPreviousItem()
            default: player.stop()
            }
        }
        return answer([
            "ok": true, "kind": "music", "action": action,
            "summary": "已发送音乐控制：\(label)"
        ])
    }

    // MARK: music_play

    /// One way to read a song request. `artist` is nil for a single token that may name a title,
    /// an artist or an album.
    struct MusicSearchPlan: Equatable {
        var title: String
        var artist: String?
    }

    /// How a request that means "this artist's that song" is split. "周杰伦的晴天" names the title
    /// last; with spaces ("晴天 周杰伦") both orders are tried, so a title and an artist must match
    /// together and a loose single-word search never plays a different song.
    static func musicSearchPlans(_ raw: String) -> [MusicSearchPlan] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let byDe = trimmed.components(separatedBy: "的")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if byDe.count >= 2, let title = byDe.last {
            return [MusicSearchPlan(title: title, artist: byDe.dropLast().joined(separator: "的"))]
        }
        let words = trimmed.components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if words.count >= 2 {
            var plans = [
                MusicSearchPlan(title: words[words.count - 1], artist: words.dropLast().joined(separator: " ")),
                MusicSearchPlan(title: words[0], artist: words.dropFirst().joined(separator: " "))
            ]
            if words.count >= 3 {
                // "Taylor Swift Love Story": the last two words are the title, the rest the artist.
                let split = words.count - 2
                plans.append(MusicSearchPlan(title: words[split...].joined(separator: " "),
                                             artist: words[..<split].joined(separator: " ")))
            }
            return plans
        }
        return [MusicSearchPlan(title: trimmed, artist: nil)]
    }

    /// music_play only reports success when the player says it is playing the track it queued.
    /// A queue alone, a stopped or paused player, or a different now-playing title is not playback.
    static func musicPlaybackVerdict(playerState: String, nowPlayingTitle: String, expectedTitle: String) -> (ok: Bool, code: String, error: String) {
        let expected = expectedTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let now = nowPlayingTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard playerState == "playing" else {
            return (false, "playback_unconfirmed",
                    "the Music app did not start playback (player state: \(playerState)); the song may be iCloud-only, or the Music app needs the owner's attention — nothing is confirmed playing")
        }
        guard !now.isEmpty else {
            return (false, "playback_unconfirmed",
                    "the Music app reports playing but not which track; ask the owner to check the iPhone")
        }
        if !expected.isEmpty, !now.contains(expected), !expected.contains(now) {
            return (false, "playback_mismatch",
                    "the Music app is playing \"\(nowPlayingTitle)\" instead of \"\(expectedTitle)\"")
        }
        return (true, "", "")
    }

    private static let musicPlay = HostTool(
        name: "music_play",
        description: "Search the iPhone media library by song title, artist or album and ask the Music app to play. May ask for media library access. A request that names both an artist and a song (周杰伦的晴天, 晴天 周杰伦) must match both together, never another song by that artist. Success is reported only when the player confirms it is playing the matched track; otherwise ok=false with code no_match, permission_denied, playback_unconfirmed or playback_mismatch and a clear error. state=playing_requested only marks a queue handed to the player. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"query":{"type":"string","minLength":1,"maxLength":120},"limit":{"type":"integer","minimum":1,"maximum":30}},"required":["query"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let raw = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return failure("query is empty", code: "bad_request") }
        let limit = min(30, max(1, int(args["limit"]) ?? 20))
        guard await musicAccess() else {
            return failure("music access denied: allow Poki to access Apple Music in iPhone Settings", code: "permission_denied")
        }
        let plans = musicSearchPlans(raw)
        let outcome: [String: Any] = await MainActor.run { () -> [String: Any] in
            var seen = Set<MPMediaEntityPersistentID>()
            var items: [MPMediaItem] = []
            func collect(_ query: MPMediaQuery) {
                for item in query.items ?? [] {
                    if seen.insert(item.persistentID).inserted {
                        items.append(item)
                    }
                    if items.count >= limit { return }
                }
            }
            // A title and an artist must match together: an AND search keeps 周杰伦's 晴天 from
            // becoming another song by 周杰伦, or someone else's 晴天.
            for plan in plans where plan.artist?.isEmpty == false {
                let combined = MPMediaQuery.songs()
                combined.addFilterPredicate(MPMediaPropertyPredicate(
                    value: plan.title, forProperty: MPMediaItemPropertyTitle, comparisonType: .contains))
                combined.addFilterPredicate(MPMediaPropertyPredicate(
                    value: plan.artist ?? "", forProperty: MPMediaItemPropertyArtist, comparisonType: .contains))
                collect(combined)
                if items.count >= limit { break }
            }
            // The whole request as one phrase (an English title with a space, for instance). Its
            // words are never searched one by one: "周杰伦 晴天" must not become another 周杰伦 song.
            if items.isEmpty, !raw.isEmpty, items.count < limit {
                let properties: [String] = [
                    MPMediaItemPropertyTitle,
                    MPMediaItemPropertyArtist,
                    MPMediaItemPropertyAlbumTitle,
                ]
                search: for property in properties {
                    let query = MPMediaQuery.songs()
                    query.addFilterPredicate(MPMediaPropertyPredicate(
                        value: raw, forProperty: property, comparisonType: .contains))
                    for item in query.items ?? [] {
                        if seen.insert(item.persistentID).inserted {
                            items.append(item)
                        }
                        if items.count >= limit { break search }
                    }
                }
            }
            guard let first = items.first else {
                let named: String
                if let plan = plans.first, plans.count == 1, let artist = plan.artist, !artist.isEmpty {
                    named = "「\(artist)」的「\(plan.title)」"
                } else {
                    named = "「\(raw)」"
                }
                return ["ok": false, "code": "no_match", "error": "媒体库里没有找到\(named)；没有播放任何歌曲"]
            }
            let player = MPMusicPlayerController.systemMusicPlayer
            player.setQueue(with: MPMediaItemCollection(items: items))
            player.play()
            var rows: [[String: Any]] = []
            for item in items.prefix(10) {
                rows.append([
                    "title": item.title ?? "",
                    "artist": item.artist ?? "",
                    "album": item.albumTitle ?? "",
                ])
            }
            let title = first.title ?? raw
            let artist = first.artist ?? ""
            let suffix = items.count > 1 ? "（共匹配 \(items.count) 首）" : ""
            return [
                "kind": "music", "state": "playing_requested",
                "matched": items.count, "tracks": rows,
                "summary": "已请求播放：\(title)" + (artist.isEmpty ? "" : " - \(artist)") + suffix,
                "expected_title": title,
            ]
        }
        if let code = outcome["code"] as? String, code == "no_match" {
            return failure(outcome["error"] as? String ?? "媒体库里没有找到匹配歌曲", code: code)
        }
        guard let expected = outcome["expected_title"] as? String else {
            return failure("could not read the matched track after queuing it", code: "playback_unconfirmed")
        }
        // Give the player time to start, then believe only what it reports. A queue that never
        // starts, or one playing another track, is not success.
        var observed = (state: "unknown", title: "")
        var verdict = musicPlaybackVerdict(playerState: observed.state, nowPlayingTitle: observed.title, expectedTitle: expected)
        for attempt in 0..<3 {
            try? await Task.sleep(nanoseconds: attempt == 0 ? 400_000_000 : 700_000_000)
            observed = await MainActor.run { () -> (state: String, title: String) in
                let player = MPMusicPlayerController.systemMusicPlayer
                return (playbackStateName(player.playbackState), player.nowPlayingItem?.title ?? "")
            }
            verdict = musicPlaybackVerdict(playerState: observed.state, nowPlayingTitle: observed.title, expectedTitle: expected)
            if verdict.ok { break }
        }
        guard verdict.ok else {
            var payload = outcome
            payload["code"] = verdict.code
            payload["error"] = verdict.error
            payload["playback_state"] = observed.state
            payload["now_playing_title"] = observed.title
            return errorAnswer(payload)
        }
        var payload = outcome
        payload["ok"] = true
        payload["state"] = "playing"
        payload["verified"] = true
        payload["playback_state"] = observed.state
        payload["summary"] = (outcome["summary"] as? String ?? "已在 iPhone 音乐中开始播放") + "（播放器已确认）"
        return answer(payload)
    }

    // MARK: weather_now

    private static let weatherNow = HostTool(
        name: "weather_now",
        description: "Current weather and the next 3 hours of rain chance. Give a city name, or latitude and longitude; without either it asks for the iPhone's location. Uses Open-Meteo, no key. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"city":{"type":"string"},"latitude":{"type":"number"},"longitude":{"type":"number"}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        var lat = double(args["latitude"])
        var lon = double(args["longitude"])
        var place = (args["city"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if lat == nil || lon == nil {
            if !place.isEmpty {
                guard let found = await geocode(place) else { return failure("could not find the city \(place)") }
                lat = found.latitude
                lon = found.longitude
                if place.isEmpty { place = found.name }
            } else {
                guard let location = await currentLocation() else {
                    return failure("no location: give a city name, or allow Poki to use location in iPhone Settings")
                }
                lat = location.coordinate.latitude
                lon = location.coordinate.longitude
                place = "当前位置"
            }
        }
        guard let latitude = lat, let longitude = lon else { return failure("latitude and longitude are missing") }
        guard let weather = await fetchWeather(latitude: latitude, longitude: longitude) else {
            return failure("weather service is unreachable")
        }
        let summary = "\(place)现在 \(weather.temperature)°C，\(weather.condition)，体感 \(weather.apparent)°C，湿度 \(weather.humidity)%，未来3小时降水概率 \(weather.rainChance)%"
        return answer([
            "ok": true, "kind": "weather", "city": place,
            "latitude": latitude, "longitude": longitude,
            "temperature_c": weather.temperature,
            "apparent_c": weather.apparent,
            "humidity_percent": weather.humidity,
            "wind_kmh": weather.wind,
            "condition": weather.condition,
            "rain_chance_percent": weather.rainChance,
            "summary": summary
        ])
    }

    // MARK: notify

    private static let notify = HostTool(
        name: "notify",
        description: "Post a local notification on this iPhone after N seconds (default 1). No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"title":{"type":"string"},"body":{"type":"string"},"seconds":{"type":"integer","minimum":0,"maximum":86400}},"required":["body"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let body = (args["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !body.isEmpty else { return failure("body is empty") }
        let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Poki"
        let seconds = clamp(int(args["seconds"]) ?? 1, 0, 86400)
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        guard granted else { return failure("notification permission denied: allow notifications for Poki in iPhone Settings") }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let trigger = seconds > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: Double(seconds), repeats: false) : nil
        let request = UNNotificationRequest(identifier: "poki-l0-\(UUID().uuidString)", content: content, trigger: trigger)
        do {
            try await center.add(request)
        } catch {
            return failure("could not post the notification: \(error.localizedDescription)")
        }
        return answer(["ok": true, "kind": "notification", "title": title, "body": body, "summary": "通知已设置：\(body)"])
    }

    // MARK: notify_list

    private static let notifyList = HostTool(
        name: "notify_list",
        description: "List Poki's pending local notifications with identifiers, titles, bodies and remaining seconds. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
    ) { _, _, _ in
        let center = UNUserNotificationCenter.current()
        let requests: [UNNotificationRequest] = await withCheckedContinuation { continuation in
            center.getPendingNotificationRequests { continuation.resume(returning: $0) }
        }
        let rows: [[String: Any]] = requests
            .filter { $0.identifier.hasPrefix("poki-l0-") }
            .map { request in
                var row: [String: Any] = [
                    "id": request.identifier,
                    "title": request.content.title,
                    "body": request.content.body
                ]
                if let trigger = request.trigger as? UNTimeIntervalNotificationTrigger {
                    row["seconds"] = Int(trigger.timeInterval.rounded())
                }
                return row
            }
        let summary = rows.isEmpty ? "没有待发的 Poki 通知" : "有 \(rows.count) 条待发通知"
        return answer(["ok": true, "kind": "notifications", "count": rows.count,
                       "notifications": rows, "summary": summary])
    }

    // MARK: notify_cancel

    private static let notifyCancel = HostTool(
        name: "notify_cancel",
        description: "Cancel one pending Poki local notification by id, or all pending Poki notifications with all=true. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"all":{"type":"boolean"}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let id = ((args["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let all = (args["all"] as? Bool) ?? false
        guard !id.isEmpty || all else { return failure("id or all=true is required") }
        let center = UNUserNotificationCenter.current()
        var ids: [String] = []
        if all {
            let requests: [UNNotificationRequest] = await withCheckedContinuation { continuation in
                center.getPendingNotificationRequests { continuation.resume(returning: $0) }
            }
            ids = requests.map { $0.identifier }.filter { $0.hasPrefix("poki-l0-") }
        } else {
            ids = [id]
        }
        if ids.isEmpty {
            return answer(["ok": true, "kind": "notifications", "count": 0,
                           "summary": "没有待取消的 Poki 通知"])
        }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        return answer(["ok": true, "kind": "notifications", "count": ids.count,
                       "summary": "已取消 \(ids.count) 条 Poki 通知"])
    }

    // MARK: file_list

    private static let fileList = HostTool(
        name: "file_list",
        description: "List files in Poki's shared Documents/PokiShared folder, visible in the iPhone Files app under On My iPhone > Poki > PokiShared. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"path":{"type":"string"},"limit":{"type":"integer","minimum":1,"maximum":100}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let relative = ((args["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let folder = safeDocumentURL(relative) else {
            return failure("path is outside Poki's shared folder")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return failure("folder not found: \(relative)")
        }
        let limit = clamp(int(args["limit"]) ?? 50, 1, 100)
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            return failure("could not list files: \(error.localizedDescription)")
        }
        let rows: [[String: Any]] = urls.prefix(limit).map { url in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            var row: [String: Any] = [
                "name": url.lastPathComponent,
                "path": documentRelativePath(url),
                "directory": values?.isDirectory ?? false
            ]
            if let size = values?.fileSize { row["size"] = size }
            if let modified = values?.contentModificationDate { row["modified"] = iso(modified) }
            return row
        }
        return answer([
            "ok": true, "kind": "files", "path": documentRelativePath(folder),
            "count": rows.count, "files": rows,
            "summary": "Poki 共享目录里有 \(rows.count) 项"
        ])
    }

    // MARK: file_read

    private static let fileRead = HostTool(
        name: "file_read",
        description: "Read one file from Poki's shared Documents/PokiShared folder. Text files return text; other files return base64. Default limit 1 MB, max 2 MB. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"path":{"type":"string"},"max_bytes":{"type":"integer","minimum":1,"maximum":2000000}},"required":["path"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let relative = ((args["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !relative.isEmpty else { return failure("path is required") }
        guard let url = safeDocumentURL(relative) else {
            return failure("path is outside Poki's shared folder")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return failure("file not found: \(relative)")
        }
        let maxBytes = clamp(int(args["max_bytes"]) ?? 1_000_000, 1, 2_000_000)
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            return failure("could not read file metadata: \(error.localizedDescription)")
        }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maxBytes else {
            return failure("file is \(size) bytes; limit is \(maxBytes); use the share sheet or a smaller file")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return failure("could not read the file: \(error.localizedDescription)")
        }
        let type = UTType(filenameExtension: url.pathExtension)
        let mime = type?.preferredMIMEType ?? "application/octet-stream"
        var result: [String: Any] = [
            "ok": true, "kind": "file", "name": url.lastPathComponent,
            "path": documentRelativePath(url), "size": size, "mime": mime
        ]
        let textExtensions = ["txt", "md", "markdown", "json", "csv", "xml", "html", "css", "js", "ts", "swift", "log"]
        if let text = String(data: data, encoding: .utf8),
           type?.conforms(to: .text) == true || type?.conforms(to: .json) == true || textExtensions.contains(url.pathExtension.lowercased()) {
            result["text"] = text
        } else {
            result["base64"] = data.base64EncodedString()
        }
        result["summary"] = "已读取文件：\(url.lastPathComponent)"
        return answer(result)
    }

    // MARK: file_write

    private static let fileWrite = HostTool(
        name: "file_write",
        description: "Write text or base64 into Poki's shared Documents/PokiShared folder, visible in the iPhone Files app. Max 1 MB. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"name":{"type":"string","maxLength":200},"text":{"type":"string"},"base64":{"type":"string"},"overwrite":{"type":"boolean"}},"required":["name"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let name = ((args["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else {
            return failure("name must be one plain file name")
        }
        let data: Data
        if let text = args["text"] as? String {
            data = Data(text.utf8)
        } else if let encoded = args["base64"] as? String, let decoded = Data(base64Encoded: encoded) {
            data = decoded
        } else {
            return failure("text or base64 is required")
        }
        guard data.count <= 1_000_000 else {
            return failure("file is larger than 1 MB")
        }
        let folder = sharedRoot
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return failure("could not create PokiShared: \(error.localizedDescription)")
        }
        let target = folder.appendingPathComponent(name)
        let overwrite = (args["overwrite"] as? Bool) ?? false
        if FileManager.default.fileExists(atPath: target.path) && !overwrite {
            return failure("file already exists; pass overwrite true to replace it")
        }
        do {
            try data.write(to: target, options: .atomic)
        } catch {
            return failure("could not write the file: \(error.localizedDescription)")
        }
        return answer([
            "ok": true, "kind": "file", "name": name,
            "path": name, "size": data.count,
            "summary": "已写入 Poki 文件目录：\(name)"
        ])
    }

    // MARK: event matching

    /// Resolve a title to one event in a bounded window. Ambiguity is returned
    /// to the caller instead of silently editing the first matching event.
    private static func matchingEvents(_ store: EKEventStore, title: String, days: Int = 60) -> [EKEvent] {
        let calendar = Calendar.current
        let start = calendar.date(byAdding: .day, value: -1, to: Date()) ?? Date()
        let end = calendar.date(byAdding: .day, value: days, to: Date()) ?? Date()
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate)
            .filter { ($0.title ?? "").localizedCaseInsensitiveContains(title) }
            .sorted { ($0.startDate ?? .distantFuture) < ($1.startDate ?? .distantFuture) }
    }

    private static func eventCandidates(_ events: [EKEvent]) -> String {
        events.prefix(5).map {
            "\($0.title ?? "") \(whenText($0.startDate ?? Date(), allDay: $0.isAllDay))"
        }.joined(separator: "、")
    }

    // MARK: permissions

    private static func eventAccess(_ store: EKEventStore) async -> Bool {
        if #available(iOS 17.0, *) {
            return (try? await store.requestFullAccessToEvents()) ?? false
        }
        return await withCheckedContinuation { continuation in
            store.requestAccess(to: .event) { granted, _ in continuation.resume(returning: granted) }
        }
    }

    private static func reminderAccess(_ store: EKEventStore) async -> Bool {
        if #available(iOS 17.0, *) {
            return (try? await store.requestFullAccessToReminders()) ?? false
        }
        return await withCheckedContinuation { continuation in
            store.requestAccess(to: .reminder) { granted, _ in continuation.resume(returning: granted) }
        }
    }

    private static func fetchReminders(_ store: EKEventStore, predicate: NSPredicate) async -> [EKReminder] {
        await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: reminders ?? [])
            }
        }
    }

    private static func dueDate(_ reminder: EKReminder) -> Date? {
        guard let components = reminder.dueDateComponents else { return nil }
        return Calendar.current.date(from: components)
    }

    private static func contactsAccess(_ store: CNContactStore) async -> Bool {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                store.requestAccess(for: .contacts) { granted, _ in continuation.resume(returning: granted) }
            }
        default:
            return false
        }
    }

    private static func musicAccess() async -> Bool {
        switch MPMediaLibrary.authorizationStatus() {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                MPMediaLibrary.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        default:
            return false
        }
    }

    private static func playbackStateName(_ state: MPMusicPlaybackState) -> String {
        switch state {
        case .playing: return "playing"
        case .paused: return "paused"
        case .stopped: return "stopped"
        case .interrupted: return "interrupted"
        case .seekingForward: return "seeking_forward"
        case .seekingBackward: return "seeking_backward"
        @unknown default: return "unknown"
        }
    }

    // MARK: location

    @MainActor
    private static func currentLocation() async -> CLLocation? {
        let one = OneShotLocation()
        return await one.get()
    }

    @MainActor
    private final class OneShotLocation: NSObject, CLLocationManagerDelegate {
        private let manager = CLLocationManager()
        private var continuation: CheckedContinuation<CLLocation?, Never>?

        func get() async -> CLLocation? {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                manager.delegate = self
                manager.desiredAccuracy = kCLLocationAccuracyKilometer
                switch manager.authorizationStatus {
                case .notDetermined:
                    manager.requestWhenInUseAuthorization()
                case .authorizedWhenInUse, .authorizedAlways:
                    manager.requestLocation()
                default:
                    finish(nil)
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(8))
                    self.finish(nil)
                }
            }
        }

        private func finish(_ location: CLLocation?) {
            continuation?.resume(returning: location)
            continuation = nil
        }

        nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
            Task { @MainActor in self.finish(locations.last) }
        }

        nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
            Task { @MainActor in self.finish(nil) }
        }

        nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
            let status = manager.authorizationStatus
            Task { @MainActor in
                switch status {
                case .authorizedWhenInUse, .authorizedAlways:
                    self.manager.requestLocation()
                case .denied, .restricted:
                    self.finish(nil)
                default:
                    break
                }
            }
        }
    }

    // MARK: weather HTTP

    private struct Weather {
        var temperature: Double
        var apparent: Double
        var humidity: Int
        var wind: Double
        var condition: String
        var rainChance: Int
    }

    private static func geocode(_ name: String) async -> (name: String, latitude: Double, longitude: Double)? {
        var components = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")
        components?.queryItems = [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "count", value: "1"),
            URLQueryItem(name: "language", value: "zh"),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = components?.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]],
              let first = results.first,
              let latitude = first["latitude"] as? Double,
              let longitude = first["longitude"] as? Double
        else { return nil }
        return ((first["name"] as? String) ?? name, latitude, longitude)
    }

    private static func fetchWeather(latitude: Double, longitude: Double) async -> Weather? {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
        components?.queryItems = [
            URLQueryItem(name: "latitude", value: String(latitude)),
            URLQueryItem(name: "longitude", value: String(longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,relative_humidity_2m,apparent_temperature,precipitation,weather_code,wind_speed_10m"),
            URLQueryItem(name: "hourly", value: "precipitation_probability"),
            URLQueryItem(name: "forecast_hours", value: "3"),
            URLQueryItem(name: "timezone", value: "auto")
        ]
        guard let url = components?.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let current = root["current"] as? [String: Any]
        else { return nil }
        let hourly = root["hourly"] as? [String: Any]
        let chances = hourly?["precipitation_probability"] as? [Int] ?? []
        let code = current["weather_code"] as? Int ?? 0
        return Weather(
            temperature: (current["temperature_2m"] as? Double) ?? 0,
            apparent: (current["apparent_temperature"] as? Double) ?? 0,
            humidity: (current["relative_humidity_2m"] as? Int) ?? 0,
            wind: (current["wind_speed_10m"] as? Double) ?? 0,
            condition: condition(code),
            rainChance: chances.max() ?? 0
        )
    }

    private static func condition(_ code: Int) -> String {
        switch code {
        case 0: return "晴"
        case 1, 2: return "少云"
        case 3: return "多云"
        case 45, 48: return "有雾"
        case 51, 53, 55, 56, 57: return "毛毛雨"
        case 61, 63, 65, 66, 67: return "下雨"
        case 71, 73, 75, 77: return "下雪"
        case 80, 81, 82: return "阵雨"
        case 85, 86: return "阵雪"
        case 95, 96, 99: return "雷雨"
        default: return "天气未知"
        }
    }

    // MARK: helpers

    private static var sharedRoot: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let shared = docs.appendingPathComponent("PokiShared", isDirectory: true)
        try? FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        return shared
    }

    private static func safeDocumentURL(_ relative: String) -> URL? {
        guard !relative.hasPrefix("/"), !relative.hasPrefix("~") else { return nil }
        let base = sharedRoot.standardizedFileURL
        let target = base.appendingPathComponent(relative).standardizedFileURL
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard target.path == base.path || target.path.hasPrefix(basePath) else { return nil }
        return target
    }

    private static func documentRelativePath(_ url: URL) -> String {
        let base = sharedRoot.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(base) else { return url.lastPathComponent }
        return String(path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func parse(_ arguments: String) -> [String: Any] {
        (arguments.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
    }

    private static func answer(_ object: [String: Any]) -> PokiCore.ToolAnswer {
        let text = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false,\"error\":\"could not encode the answer\"}"
        return PokiCore.ToolAnswer(text: text, jpeg: nil, isError: false)
    }

    private static func failure(_ message: String, code: String? = nil) -> PokiCore.ToolAnswer {
        var object: [String: Any] = ["ok": false, "error": message]
        if let code { object["code"] = code }
        let text = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false,\"error\":\"error\"}"
        return PokiCore.ToolAnswer(text: text, jpeg: nil, isError: true)
    }

    /// A failed answer that still carries the detail it learned (matched count, player state).
    private static func errorAnswer(_ object: [String: Any]) -> PokiCore.ToolAnswer {
        var payload = object
        payload["ok"] = false
        let text = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false,\"error\":\"error\"}"
        return PokiCore.ToolAnswer(text: text, jpeg: nil, isError: true)
    }

    private static func int(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let n = value as? Double { return Int(n) }
        if let s = value as? String { return Int(s) }
        return nil
    }

    /// A JSON boolean, also from the strings and numbers a model sometimes sends instead.
    private static func bool(_ value: Any?) -> Bool? {
        if let value = value as? Bool { return value }
        if let value = value as? Int { return value != 0 }
        if let value = value as? Double { return value != 0 }
        if let value = value as? String {
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    private static func double(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? Int { return Double(n) }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private static func clamp(_ value: Int, _ low: Int, _ high: Int) -> Int {
        min(max(value, low), high)
    }

    private static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "normal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func networkType() async -> String {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "poki.device.network")
            var finished = false
            func finish(_ value: String) {
                guard !finished else { return }
                finished = true
                continuation.resume(returning: value)
                monitor.cancel()
            }
            monitor.pathUpdateHandler = { path in
                guard path.status == .satisfied else {
                    finish("offline")
                    return
                }
                if path.usesInterfaceType(.wifi) {
                    finish("wifi")
                } else if path.usesInterfaceType(.cellular) {
                    finish("cellular")
                } else if path.usesInterfaceType(.wiredEthernet) {
                    finish("ethernet")
                } else {
                    finish("other")
                }
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1) {
                finish("unknown")
            }
        }
    }

    private static func parseDate(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: string) { return date }
        let local = DateFormatter()
        local.locale = Locale(identifier: "zh_CN")
        local.dateFormat = "yyyy-MM-dd HH:mm"
        return local.date(from: string)
    }

    private static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func human(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    /// "12月5日" for an all-day event's day.
    private static func dayText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }

    /// An all-day event reads "12月5日 全天" rather than a midnight clock time.
    static func whenText(_ start: Date, allDay: Bool) -> String {
        allDay ? "\(dayText(start)) 全天" : human(start)
    }
}
