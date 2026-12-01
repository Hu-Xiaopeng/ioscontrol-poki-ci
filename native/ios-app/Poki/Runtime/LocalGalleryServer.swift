import CryptoKit
import Foundation
import Network
import Photos
import UIKit

/// The LAN gallery: a phone on the same Wi-Fi loads thumbnails and previews as raw JPEG bytes
/// straight from this iPhone, without a computer, the relay, or base64 inside a JSON response.
///
/// `GET /g/<phone>/<secret>/thumb?id=<asset>&w=160`
/// `GET /g/<phone>/<secret>/preview?id=<asset>&w=1600`
///
/// `<phone>` is the base32 relay identity and `<secret>` hashes to one of the connector secrets,
/// exactly as the MCP URL proves them. This listener never answers MCP requests: the tools keep
/// running over the existing local (47100/47101) and relay links.
final class LocalGalleryServer: @unchecked Sendable {
    static let port: NWEndpoint.Port = 47_102
    static let service = "_pokig._tcp"
    private static let maxHead = 16 << 10

    private let queue = DispatchQueue(label: "poki.local-gallery")
    private let lock = NSLock()
    private var listener: NWListener?
    private let identity: @Sendable () -> (phone: String, hashes: [String])?
    private let log: @Sendable (String) -> Void

    init(identity: @escaping @Sendable () -> (phone: String, hashes: [String])?,
         log: @escaping @Sendable (String) -> Void) {
        self.identity = identity
        self.log = log
    }

    func start(name: String) {
        if lock.withLock({ listener != nil }) { return }
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.includePeerToPeer = false
            let listener = try NWListener(using: parameters, on: Self.port)
            listener.service = NWListener.Service(name: String(name.prefix(60)), type: Self.service)
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self, weak listener, log] state in
                switch state {
                case .ready: log("gallery listening on port \(Self.port.rawValue)")
                case .failed(let error):
                    log("gallery listener failed: \(error)")
                    listener?.cancel()
                    self?.forget(listener)
                default: break
                }
            }
            lock.withLock { self.listener = listener }
            listener.start(queue: queue)
        } catch {
            log("gallery listener could not start: \(error)")
        }
    }

    func stop() {
        let current = lock.withLock { () -> NWListener? in
            defer { listener = nil }
            return listener
        }
        current?.cancel()
    }

    private func forget(_ failed: NWListener?) {
        lock.withLock { if listener === failed { listener = nil } }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        Task {
            defer { connection.cancel() }
            do {
                let head = try await readHead(connection)
                let response = await respond(to: head)
                try await send(connection, response)
            } catch {
                log("gallery connection ended: \(error)")
            }
        }
    }

    // MARK: - HTTP

    private struct Request {
        let method: String
        let path: String
        let query: [String: String]
    }

    private struct Response {
        var code = 200
        var headers: [String: String] = [:]
        var body = Data()

        var reason: String {
            switch code {
            case 200: return "OK"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 404: return "Not Found"
            case 405: return "Method Not Allowed"
            default: return "Error"
            }
        }
    }

    private func respond(to head: Data) async -> Response {
        guard let request = parse(head) else { return Response(code: 400) }
        guard request.method == "GET" else { return Response(code: 405) }
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 4, parts[0] == "g" else { return Response(code: 404) }
        guard let who = identity(), parts[1] == who.phone,
              who.hashes.contains(Self.hash(parts[2])) else {
            log("gallery refused an unpaired client")
            return Response(code: 401)
        }
        guard let id = request.query["id"], !id.isEmpty,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            return Response(code: 404)
        }
        let width = Self.clamp(Int(request.query["w"] ?? "") ?? 0,
                               low: parts[3] == "thumb" ? 32 : 320,
                               high: parts[3] == "thumb" ? 512 : 2048)
        let preview = parts[3] == "preview"
        guard parts[3] == "thumb" || preview else { return Response(code: 404) }
        guard let jpeg = await Self.jpeg(asset, max: width, quality: preview ? 0.85 : 0.8, local: !preview) else {
            return Response(code: 404)
        }
        var response = Response()
        response.headers["Content-Type"] = "image/jpeg"
        response.headers["Cache-Control"] = "max-age=300"
        response.body = jpeg
        return response
    }

    private func parse(_ head: Data) -> Request? {
        guard let text = String(data: head, encoding: .utf8),
              let line = text.components(separatedBy: "\r\n").first else { return nil }
        let fields = line.split(separator: " ")
        guard fields.count >= 2 else { return nil }
        var target = String(fields[1])
        if let scheme = target.range(of: "://") {
            let rest = target[scheme.upperBound...]
            target = rest.firstIndex(of: "/").map { String(rest[$0...]) } ?? "/"
        }
        var path = target
        var query: [String: String] = [:]
        if let mark = target.firstIndex(of: "?") {
            path = String(target[..<mark])
            for pair in target[target.index(after: mark)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard kv.count == 2 else { continue }
                let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                query[key] = String(kv[1]).removingPercentEncoding ?? String(kv[1])
            }
        }
        return Request(method: String(fields[0]).uppercased(), path: path, query: query)
    }

    private func readHead(_ connection: NWConnection) async throws -> Data {
        var buffer = Data()
        while buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
            if buffer.count > Self.maxHead { throw HTTPFailure("header too large") }
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8 << 10) { data, _, done, error in
                    if let error { continuation.resume(throwing: error); return }
                    if let data, !data.isEmpty { continuation.resume(returning: data); return }
                    continuation.resume(throwing: HTTPFailure(done ? "closed" : "empty read"))
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }

    private func send(_ connection: NWConnection, _ response: Response) async throws {
        var head = "HTTP/1.1 \(response.code) \(response.reason)\r\n"
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = "close"
        for (key, value) in headers { head += "\(key): \(value)\r\n" }
        head += "\r\n"
        var payload = Data(head.utf8)
        payload.append(response.body)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: payload, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    // MARK: - Photos

    /// A thumbnail comes from the phone itself (`local`), so the grid never waits on iCloud; a
    /// preview may download the original when it is only in the cloud.
    private static func jpeg(_ asset: PHAsset, max: Int, quality: CGFloat, local: Bool) async -> Data? {
        let size = CGSize(width: max, height: max)
        return await withCheckedContinuation { continuation in
            let once = OnceFlag()
            func finish(_ data: Data?) {
                guard once.take() else { return }
                continuation.resume(returning: data)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + (local ? 6 : 20)) { finish(nil) }
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = !local
            options.deliveryMode = local ? .fastFormat : .highQualityFormat
            options.resizeMode = .fast
            PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFit,
                                                  options: options) { image, info in
                if !local, info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                finish(image?.jpegData(compressionQuality: quality))
            }
        }
    }

    private static func hash(_ secret: String) -> String {
        SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func clamp(_ value: Int, low: Int, high: Int) -> Int {
        min(high, max(low, value))
    }
}

private struct HTTPFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Resumes one continuation from whichever comes first: the photo, the timeout, or a cancel.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}
