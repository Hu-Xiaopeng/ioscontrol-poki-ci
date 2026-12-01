import Foundation
import MapKit
import PokiCore
import UIKit

/// L1 tools that hand work to another app on the phone: open a URL or a Shortcut, and look up
/// places or a route with MapKit. They need no new entitlement; the session must be in front.
enum LinkTools {
    static let all: [HostTool] = [openURL, mapSearch, mapRoute]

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
        let opened = await MainActor.run { () -> Bool in
            UIApplication.shared.open(url)
            return true
        }
        return answer(["ok": opened, "opened": raw, "summary": "已交给 \(scheme) 处理"])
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

    private static func failure(_ message: String) -> PokiCore.ToolAnswer {
        let object: [String: Any] = ["ok": false, "error": message]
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
