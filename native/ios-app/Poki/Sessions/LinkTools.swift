import Foundation
import MapKit
import PokiCore
import UIKit
import Contacts

/// L1 tools that hand work to another app on the phone: open a URL or a Shortcut, and look up
/// places or a route with MapKit. They need no new entitlement; the session must be in front.
enum LinkTools {
    static let all: [HostTool] = [openURL, mapSearch, mapRoute, placeCall, smsCompose, mapsOpenRoute]

    /// Shortcuts, the common apps and the system schemes. Anything else is refused.
    private static let schemes: Set<String> = [
        "shortcuts", "maps", "tel", "sms", "mailto", "facetime", "music", "applemusic",
        "https", "http", "weixin", "alipays", "taobao", "bilibili", "zhihu", "weibo",
        "instagram", "x", "twitter", "youtube", "spotify", "notion", "slack", "gmail",
    ]

    private static let openURL = HostTool(
        name: "open_url",
        description: "Open a URL or run a Shortcut on the iPhone, handing the next step to that app: shortcuts://run-shortcut?name=..., maps://?q=..., tel:, sms:, mailto:, or an https link. Only known schemes are allowed. Needs the session in front.",
        schemaJSON: #"{"type":"object","properties":{"url":{"type":"string","maxLength":2000}},"required":["url"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let raw = ((args["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else {
            return failure("url is not valid")
        }
        guard schemes.contains(scheme) else {
            return failure("scheme \(scheme) is not allowed; use shortcuts, maps, tel, sms, mailto or https")
        }
        // iOS answers whether it accepted the URL. A refused open (wrong app state, no handler) must
        // not read as "handed over".
        guard await open(url) else {
            return failure("iOS 没有打开 \(scheme) 链接：\(raw)。请确认 Poki 在前台、目标 App 已安装，然后重试",
                           code: "open_failed")
        }
        return answer(["ok": true, "opened": raw, "confirmed": "ios_open_accepted",
                       "summary": "已交给 \(scheme) 处理"])
    }

    private static let mapSearch = HostTool(
        name: "maps_search",
        description: "Search places on the iPhone with MapKit: name, address, coordinates and phone. Works without opening Maps.",
        schemaJSON: #"{"type":"object","properties":{"query":{"type":"string","maxLength":200},"limit":{"type":"integer","minimum":1,"maximum":10}},"required":["query"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return failure("query is empty") }
        let limit = min(10, max(1, int(args["limit"]) ?? 5))
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        let search = MKLocalSearch(request: request)
        do {
            let response = try await start(search)
            var rows: [[String: Any]] = []
            for item in response.mapItems.prefix(limit) {
                var row: [String: Any] = [
                    "name": item.name ?? "",
                    "lat": item.placemark.coordinate.latitude,
                    "lon": item.placemark.coordinate.longitude,
                ]
                if let address = item.placemark.title, !address.isEmpty { row["address"] = address }
                if let phone = item.phoneNumber, !phone.isEmpty { row["phone"] = phone }
                rows.append(row)
            }
            return answer(["ok": true, "kind": "maps_search", "query": query, "places": rows,
                           "summary": "找到 \(rows.count) 个地点"])
        } catch {
            return failure("地图搜索失败：\(error.localizedDescription)")
        }
    }

    private static let mapRoute = HostTool(
        name: "maps_route",
        description: "Driving, walking or transit time between two places on the iPhone, with distance and expected arrival minutes. Works without opening Maps.",
        schemaJSON: #"{"type":"object","properties":{"from":{"type":"string","maxLength":200},"to":{"type":"string","maxLength":200},"mode":{"type":"string","enum":["driving","walking","transit"]}},"required":["from","to"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let from = ((args["from"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let to = ((args["to"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !from.isEmpty, !to.isEmpty else { return failure("from and to are required") }
        let mode: MKDirectionsTransportType = (args["mode"] as? String) == "walking" ? .walking
            : ((args["mode"] as? String) == "transit" ? .transit : .automobile)
        do {
            let source = try await placemark(from)
            let target = try await placemark(to)
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: source)
            request.destination = MKMapItem(placemark: target)
            request.transportType = mode
            let response = try await directions(request)
            guard let route = response.routes.first else { return failure("没有找到路线") }
            return answer([
                "ok": true, "kind": "maps_route",
                "from": from, "to": to,
                "minutes": Int(route.expectedTravelTime / 60),
                "distance_km": Int(route.distance / 1000),
                "summary": "\(from) → \(to)：约 \(Int(route.expectedTravelTime / 60)) 分钟，\(Int(route.distance / 1000)) 公里"
            ])
        } catch {
            return failure("路线查询失败：\(error.localizedDescription)")
        }
    }

    /// Opens the system call confirmation UI. It never claims that a call was placed:
    /// iOS requires the owner to confirm the green call button.
    private static let placeCall = HostTool(
        name: "place_call",
        description: "Resolve a contact name or phone number and open the iPhone call confirmation page. This only opens the dialer; iOS still requires the owner to press the call button. Returns state=dialer_opened, never state=called.",
        schemaJSON: #"{"type":"object","properties":{"target":{"type":"string","maxLength":120},"contact_id":{"type":"string","maxLength":200}},"required":["target"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let raw = ((args["target"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return failure("target is empty") }
        let contactID = (args["contact_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved: ResolvedTarget
        do {
            resolved = try await resolveTarget(raw, contactID: contactID)
        } catch let ambiguous as AmbiguousTarget {
            let names = ambiguous.candidates
                .compactMap { $0["name"] as? String }
                .filter { !$0.isEmpty }
                .joined(separator: "、")
            return failureObject([
                "ok": false,
                "code": "ambiguous",
                "error": "找到多个匹配联系人：\(names)。请指定号码或在通讯录里确认后重试。",
                "candidates": ambiguous.candidates,
            ])
        } catch {
            return failure(error.localizedDescription)
        }
        let digits = dialable(resolved.number)
        guard digits.count >= 3, let url = URL(string: "tel:\(digits)") else {
            return failure("号码无法拨号：\(resolved.number)")
        }
        guard await open(url) else {
            return failure("iOS 没有接受拨号链接，电话确认页没有打开。请先在 iPhone 上打开 Poki 并保持在前台，再重试",
                           code: "dialer_unconfirmed")
        }
        return answer([
            "ok": true, "kind": "call_dialer", "state": "dialer_opened", "confirmed": "ios_open_accepted",
            "target": resolved.name, "number_masked": masked(digits),
            "summary": "已打开拨打 \(resolved.name)（\(masked(digits))）的确认页；需在 iPhone 上点绿色按钮才会拨出",
        ])
    }

    /// Opens the Messages composer with the recipient and body prefilled. It never
    /// claims that a message was sent: the owner still presses Send.
    private static let smsCompose = HostTool(
        name: "sms_compose",
        description: "Resolve a contact name or phone number and open the iPhone SMS composer with recipient and body prefilled. This only opens the composer; iOS still requires the owner to press Send. Returns state=composer_opened, never state=sent.",
        schemaJSON: #"{"type":"object","properties":{"target":{"type":"string","maxLength":120},"body":{"type":"string","maxLength":2000},"contact_id":{"type":"string","maxLength":200}},"required":["target"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let raw = ((args["target"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return failure("target is empty") }
        let body = ((args["body"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let contactID = (args["contact_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved: ResolvedTarget
        do {
            resolved = try await resolveTarget(raw, contactID: contactID)
        } catch let ambiguous as AmbiguousTarget {
            let names = ambiguous.candidates
                .compactMap { $0["name"] as? String }
                .filter { !$0.isEmpty }
                .joined(separator: "、")
            return failureObject([
                "ok": false,
                "code": "ambiguous",
                "error": "找到多个匹配联系人：\(names)。请指定号码或在通讯录里确认后重试。",
                "candidates": ambiguous.candidates,
            ])
        } catch {
            return failure(error.localizedDescription)
        }
        let digits = dialable(resolved.number)
        guard digits.count >= 3 else { return failure("号码无法发送短信：\(resolved.number)") }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&?=+#")
        let encodedBody = body.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let urlText = encodedBody.isEmpty ? "sms:\(digits)" : "sms:\(digits)&body=\(encodedBody)"
        guard let url = URL(string: urlText) else { return failure("短信链接无效") }
        guard await open(url) else {
            return failure("iOS 没有接受短信链接，短信页没有打开。请先在 iPhone 上打开 Poki 并保持在前台，再重试",
                           code: "composer_unconfirmed")
        }
        let detail = body.isEmpty ? "正文为空" : "已请求预填正文"
        return answer([
            "ok": true, "kind": "sms_compose", "state": "composer_opened", "confirmed": "ios_open_accepted",
            "target": resolved.name, "number_masked": masked(digits), "body_requested": !body.isEmpty,
            "summary": "已打开给 \(resolved.name)（\(masked(digits))）的短信页，\(detail)；需在 iPhone 上点发送",
        ])
    }

    /// Opens Maps with a route preview. This does not start turn-by-turn navigation;
    /// the owner still taps "Go" in Maps.
    private static let mapsOpenRoute = HostTool(
        name: "maps_open_route",
        description: "Open the iPhone Maps app with a route preview to a destination. Optionally computes the expected minutes first. This only opens the route preview; the owner still taps Start in Maps. Returns state=route_opened.",
        schemaJSON: #"{"type":"object","properties":{"to":{"type":"string","maxLength":200},"from":{"type":"string","maxLength":200},"mode":{"type":"string","enum":["driving","walking","transit"]}},"required":["to"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        let to = ((args["to"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !to.isEmpty else { return failure("destination is empty") }
        let from = ((args["from"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = (args["mode"] as? String) ?? "driving"
        let flag = mode == "walking" ? "w" : (mode == "transit" ? "r" : "d")
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&?=+#")
        let encodedTo = to.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let encodedFrom = from.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        var urlText = "maps://?daddr=\(encodedTo)&dirflg=\(flag)"
        if !encodedFrom.isEmpty { urlText += "&saddr=\(encodedFrom)" }
        guard let url = URL(string: urlText) else { return failure("导航链接无效") }
        let modeText = mode == "walking" ? "步行" : (mode == "transit" ? "公交" : "驾车")
        var detail = "到 \(to) 的\(modeText)路线"
        if let minutes = await estimatedMinutes(to: to, from: from, mode: mode) {
            detail += "，预计 \(minutes) 分钟"
        }
        guard await open(url) else {
            return failure("iOS 没有接受地图链接，路线页没有打开。请先在 iPhone 上打开 Poki 并保持在前台，再重试",
                           code: "route_unconfirmed")
        }
        return answer([
            "ok": true, "kind": "maps_route", "state": "route_opened", "confirmed": "ios_open_accepted",
            "to": to, "mode": mode,
            "summary": "已在 iPhone 地图打开\(detail)；需在地图里点开始导航",
        ])
    }

    private struct ResolvedTarget {
        let name: String
        let number: String
    }

    private struct AmbiguousTarget: Error {
        let candidates: [[String: Any]]
    }

    private static func resolveTarget(_ raw: String, contactID: String?) async throws -> ResolvedTarget {
        if let contactID, !contactID.isEmpty {
            let store = CNContactStore()
            guard await contactsAccess(store) else {
                throw LinkFailure("通讯录权限未开启：请在 iPhone 设置里允许 Poki 访问通讯录")
            }
            let keys: [CNKeyDescriptor] = [
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactOrganizationNameKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor,
            ]
            guard let contact = try? store.unifiedContact(withIdentifier: contactID, keysToFetch: keys),
                  let phone = contact.phoneNumbers.first?.value.stringValue else {
                throw LinkFailure("没有找到这个联系人的号码")
            }
            return ResolvedTarget(name: displayName(contact), number: phone)
        }
        if looksLikePhone(raw) {
            return ResolvedTarget(name: raw, number: raw)
        }
        let store = CNContactStore()
        guard await contactsAccess(store) else {
            throw LinkFailure("通讯录权限未开启：请在 iPhone 设置里允许 Poki 访问通讯录")
        }
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
        ]
        let predicate = CNContact.predicateForContacts(matchingName: raw)
        let contacts: [CNContact]
        do {
            contacts = try store.unifiedContacts(matching: predicate, keysToFetch: keys)
        } catch {
            throw LinkFailure("读取通讯录失败：\(error.localizedDescription)")
        }
        let withPhones = contacts.filter { !$0.phoneNumbers.isEmpty }
        guard !withPhones.isEmpty else {
            throw LinkFailure("通讯录里没有找到有号码的 \(raw)")
        }
        if withPhones.count > 1 {
            let candidates: [[String: Any]] = withPhones.prefix(6).map { contact in
                var row: [String: Any] = [
                    "id": contact.identifier,
                    "name": displayName(contact),
                ]
                row["phones"] = contact.phoneNumbers.map { masked(dialable($0.value.stringValue)) }
                return row
            }
            throw AmbiguousTarget(candidates: candidates)
        }
        let contact = withPhones[0]
        return ResolvedTarget(name: displayName(contact), number: contact.phoneNumbers[0].value.stringValue)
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

    private static func displayName(_ contact: CNContact) -> String {
        let name = [contact.givenName, contact.familyName]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return name.isEmpty ? contact.organizationName : name
    }

    private static func looksLikePhone(_ text: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "+0123456789 -()")
        guard !text.isEmpty, text.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return text.filter(\.isNumber).count >= 3
    }

    private static func dialable(_ number: String) -> String {
        number.filter { $0.isNumber || $0 == "+" }
    }

    private static func masked(_ number: String) -> String {
        let digits = number.filter(\.isNumber)
        guard digits.count > 4 else { return "***" }
        return "***" + String(digits.suffix(4))
    }

    /// Asks iOS to open `url` and waits for its answer: true only when the system accepted the URL
    /// (the target app or system confirmation is being brought up). The old code deferred the open
    /// and reported success without ever hearing back, so a refused `tel:` read as a dialer opening.
    /// A backgrounded app cannot open URLs at all: that is answered at once instead of waiting on a
    /// completion iOS may never send, and a 4 s cap keeps a silent system from holding the tool open.
    private static func open(_ url: URL) async -> Bool {
        let state = await MainActor.run { UIApplication.shared.applicationState }
        guard state != .background else { return false }
        let answer = OpenAnswer()
        return await withCheckedContinuation { continuation in
            guard answer.begin(continuation) else { return }
            Task { @MainActor in
                UIApplication.shared.open(url, options: [:]) { opened in
                    answer.finish(opened)
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { answer.finish(false) }
        }
    }

    private static func estimatedMinutes(to: String, from: String, mode: String) async -> Int? {
        do {
            let destination = try await placemark(to)
            let request = MKDirections.Request()
            if from.isEmpty {
                request.source = MKMapItem.forCurrentLocation()
            } else {
                request.source = MKMapItem(placemark: try await placemark(from))
            }
            request.destination = MKMapItem(placemark: destination)
            request.transportType = transport(mode)
            let response = try await directions(request)
            guard let route = response.routes.first else { return nil }
            return max(1, Int(route.expectedTravelTime / 60))
        } catch {
            return nil
        }
    }

    private static func transport(_ mode: String) -> MKDirectionsTransportType {
        mode == "walking" ? .walking : (mode == "transit" ? .transit : .automobile)
    }

    private static func placemark(_ text: String) async throws -> MKPlacemark {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        let response = try await start(MKLocalSearch(request: request))
        guard let item = response.mapItems.first else { throw LinkFailure("没有找到地点：\(text)") }
        return item.placemark
    }

    private static func start(_ search: MKLocalSearch) async throws -> MKLocalSearch.Response {
        try await withCheckedThrowingContinuation { continuation in
            search.start { response, error in
                if let error { continuation.resume(throwing: error); return }
                guard let response else { continuation.resume(throwing: LinkFailure("空结果")); return }
                continuation.resume(returning: response)
            }
        }
    }

    private static func directions(_ request: MKDirections.Request) async throws -> MKDirections.Response {
        try await withCheckedThrowingContinuation { continuation in
            MKDirections(request: request).calculate { response, error in
                if let error { continuation.resume(throwing: error); return }
                guard let response else { continuation.resume(throwing: LinkFailure("空路线")); return }
                continuation.resume(returning: response)
            }
        }
    }

    private static func parse(_ arguments: String) -> [String: Any] {
        (arguments.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? Double { return Int(number) }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func answer(_ object: [String: Any]) -> PokiCore.ToolAnswer {
        let text = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
        return PokiCore.ToolAnswer(text: text, jpeg: nil, isError: false)
    }

    private static func failure(_ message: String, code: String? = nil) -> PokiCore.ToolAnswer {
        var object: [String: Any] = ["ok": false, "error": message]
        if let code { object["code"] = code }
        return failureObject(object)
    }

    private static func failureObject(_ object: [String: Any]) -> PokiCore.ToolAnswer {
        let text = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
        return PokiCore.ToolAnswer(text: text, jpeg: nil, isError: true)
    }
}

private struct LinkFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Resumes the openURL continuation once: iOS's completion, or the timeout, whichever speaks first.
private final class OpenAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var result: Bool?

    func begin(_ waiter: CheckedContinuation<Bool, Never>) -> Bool {
        lock.lock()
        if let result { lock.unlock(); waiter.resume(returning: result); return false }
        continuation = waiter
        lock.unlock()
        return true
    }

    func finish(_ value: Bool) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = value
        let waiter = continuation
        continuation = nil
        lock.unlock()
        waiter?.resume(returning: value)
    }
}
