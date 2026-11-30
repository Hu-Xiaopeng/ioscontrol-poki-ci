import Foundation
import PokiCore
import EventKit
import Contacts
import CoreLocation
import UIKit
import UserNotifications

/// L0 tools: things Poki can do without reading the screen, unlocking the phone, or asking a model.
/// They are registered as MCP tools, so the Huawei app (or any MCP client) can call them directly.
///
/// Every tool answers with one compact JSON object. `ok` is false on failure and `error` says why;
/// `summary` is the sentence the phone can read aloud.
enum LocalTools {
    static let all: [HostTool] = [
        deviceInfo, calendarQuery, calendarCreate, reminderCreate,
        contactSearch, weatherNow, notify
    ]

    // MARK: device_info

    private static let deviceInfo = HostTool(
        name: "device_info",
        description: "Read this iPhone's model, iOS version, battery, storage, locale and time zone. No permission and no screen read.",
        schemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
    ) { _, _, _ in
        UIDevice.current.isBatteryMonitoringEnabled = true
        let battery = UIDevice.current.batteryLevel < 0 ? nil : Int((UIDevice.current.batteryLevel * 100).rounded())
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
            "battery_percent": battery as Any,
            "charging": UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full,
            "locale": Locale.current.identifier,
            "time_zone": tz.identifier,
            "utc_offset_minutes": tz.secondsFromGMT() / 60,
            "storage": storage,
            "summary": "\(UIDevice.current.model)，\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)，电量 \(battery.map { "\($0)%" } ?? "未知")"
        ]
        return answer(obj)
    }

    // MARK: calendar_query

    private static let calendarQuery = HostTool(
        name: "calendar_query",
        description: "List calendar events in the next N days (default 7, max 60). No screen read and no unlock. Answers with title, start, end, calendar and location.",
        schemaJSON: #"{"type":"object","properties":{"days":{"type":"integer","minimum":1,"maximum":60},"limit":{"type":"integer","minimum":1,"maximum":50}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let days = clamp(int(args["days"]) ?? 7, 1, 60)
        let limit = clamp(int(args["limit"]) ?? 15, 1, 50)
        let store = EKEventStore()
        guard await eventAccess(store) else { return failure("calendar access denied: allow Poki to see the calendar in iPhone Settings") }
        let start = Date()
        let end = Calendar.current.date(byAdding: .day, value: days, to: start) ?? start.addingTimeInterval(7 * 86400)
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = store.events(matching: predicate)
            .sorted { $0.startDate < $1.startDate }
            .prefix(limit)
        let rows: [[String: Any]] = events.map { event in
            [
                "title": event.title ?? "",
                "start": iso(event.startDate),
                "end": iso(event.endDate),
                "calendar": event.calendar?.title ?? "",
                "location": event.location ?? "",
                "all_day": event.isAllDay
            ]
        }
        let summary = rows.isEmpty
            ? "未来 \(days) 天没有日程"
            : "未来 \(days) 天有 \(rows.count) 个日程，最近的是 \(rows[0]["title"] as? String ?? "") \(rows[0]["start"] as? String ?? "")"
        return answer(["ok": true, "kind": "calendar", "count": rows.count, "events": rows, "summary": summary])
    }

    // MARK: calendar_create

    private static let calendarCreate = HostTool(
        name: "calendar_create",
        description: "Create a calendar event. start is ISO 8601 (or yyyy-MM-dd HH:mm); minutes defaults to 60. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"title":{"type":"string"},"start":{"type":"string"},"minutes":{"type":"integer","minimum":1,"maximum":1440},"notes":{"type":"string"},"location":{"type":"string"}},"required":["title","start"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        guard let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return failure("title is empty")
        }
        guard let start = parseDate(args["start"] as? String) else {
            return failure("start is not a date; send ISO 8601, for example 2026-12-01T10:00:00+08:00")
        }
        let minutes = clamp(int(args["minutes"]) ?? 60, 1, 1440)
        let store = EKEventStore()
        guard await eventAccess(store) else { return failure("calendar access denied: allow Poki to see the calendar in iPhone Settings") }
        guard let calendar = store.defaultCalendarForNewEvents else { return failure("no writable calendar on this iPhone") }
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = title
        event.startDate = start
        event.endDate = start.addingTimeInterval(Double(minutes) * 60)
        if let notes = args["notes"] as? String, !notes.isEmpty { event.notes = notes }
        if let location = args["location"] as? String, !location.isEmpty { event.location = location }
        do {
            try store.save(event, span: .thisEvent, commit: true)
        } catch {
            return failure("could not save the event: \(error.localizedDescription)")
        }
        return answer([
            "ok": true, "kind": "calendar", "id": event.eventIdentifier ?? "",
            "title": title, "start": iso(start), "end": iso(event.endDate),
            "calendar": calendar.title,
            "summary": "已加入日历：\(title)，\(human(start))"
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

    private static func parse(_ arguments: String) -> [String: Any] {
        (arguments.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
    }

    private static func answer(_ object: [String: Any]) -> PokiCore.ToolAnswer {
        let text = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false,\"error\":\"could not encode the answer\"}"
        return PokiCore.ToolAnswer(text: text, jpeg: nil, isError: false)
    }

    private static func failure(_ message: String) -> PokiCore.ToolAnswer {
        let text = (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": message], options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false,\"error\":\"error\"}"
        return PokiCore.ToolAnswer(text: text, jpeg: nil, isError: true)
    }

    private static func int(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let n = value as? Double { return Int(n) }
        if let s = value as? String { return Int(s) }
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
}
