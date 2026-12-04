import CryptoKit
import Foundation
import Network
import Photos
import UIKit

/// The LAN gallery: a phone on the same Wi-Fi loads thumbnails, previews and original media as raw
/// bytes straight from this iPhone, without a computer, the relay, or base64 inside a JSON response.
///
/// `GET /g/<phone>/<secret>/thumb?id=<asset>&w=160`
/// `GET /g/<phone>/<secret>/preview?id=<asset>&w=1600`
/// `GET /g/<phone>/<secret>/orig?id=<asset>` (albums and videos; supports one byte range)
///
/// `<phone>` is the base32 relay identity and `<secret>` hashes to one of the connector secrets,
/// exactly as the MCP URL proves them. This listener never answers MCP requests: the tools keep
/// running over the existing local (47100/47101) and relay links.
final class LocalGalleryServer: @unchecked Sendable {
    static let port: NWEndpoint.Port = 47_102
    static let service = "_pokig._tcp"
    private static let maxHead = 16 << 10
    private static let chunkSize = 64 << 10
    private static let maxCachedVideos = 2

    private let queue = DispatchQueue(label: "poki.local-gallery")
    private let lock = NSLock()
    private var listener: NWListener?
    private let identity: @Sendable () -> (phone: String, hashes: [String])?
    private let log: @Sendable (String) -> Void

    private let videoLock = NSLock()
    private var videoFiles: [String: VideoFile] = [:]
    private var videoOrder: [String] = []
    private let videoDirectory: URL

    /// Thumbnails and previews are small and asked for again as a grid scrolls back, so the last
    /// few hundred live in memory. A 60-tile first screen also asks for 60 connections at once:
    /// the gate keeps at most eight PhotoKit renders running, and an in-flight table makes two
    /// requests for the same image share one render.
    private let imageCache = NSCache<NSString, NSData>()
    private let imageGate = GalleryGate(limit: 8)
    private let inflightLock = NSLock()
    private var inflight: [String: Task<Data?, Never>] = [:]

    init(identity: @escaping @Sendable () -> (phone: String, hashes: [String])?,
         log: @escaping @Sendable (String) -> Void) {
        self.identity = identity
        self.log = log
        self.videoDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("poki-gallery-\(UUID().uuidString)", isDirectory: true)
        imageCache.countLimit = 512
        imageCache.totalCostLimit = 64 << 20
    }

    func start(name: String) {
        if lock.withLock({ listener != nil }) { return }
        do {
            try FileManager.default.createDirectory(at: videoDirectory, withIntermediateDirectories: true)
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
        clearVideoCache()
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
                await finish(connection)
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
        let headers: [String: String]
    }

    private struct Response {
        var code = 200
        var headers: [String: String] = [:]
        var body = Data()
        var fileURL: URL?
        var fileOffset: Int64 = 0
        var fileLength: Int64 = 0
        var headOnly = false

        var reason: String {
            switch code {
            case 200: return "OK"
            case 206: return "Partial Content"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 404: return "Not Found"
            case 405: return "Method Not Allowed"
            case 416: return "Range Not Satisfiable"
            case 500: return "Internal Server Error"
            default: return "Error"
            }
        }
    }

    private enum RangeSelection {
        case full
        case partial(start: Int64, end: Int64)
        case invalid
    }

    private func respond(to head: Data) async -> Response {
        guard let request = parse(head) else { return Response(code: 400) }
        guard request.method == "GET" || request.method == "HEAD" else { return Response(code: 405) }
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

        let headOnly = request.method == "HEAD"
        let route = parts[3]
        if route == "thumb" || route == "preview" {
            let width = Self.clamp(Int(request.query["w"] ?? "") ?? 0,
                                   low: route == "thumb" ? 32 : 320,
                                   high: route == "thumb" ? 512 : 2048)
            let preview = route == "preview"
            guard let jpeg = await cachedJPEG(asset, max: width, quality: preview ? 0.85 : 0.8, local: !preview) else {
                return Response(code: 404)
            }
            var response = Response()
            response.headOnly = headOnly
            response.headers["Content-Type"] = "image/jpeg"
            response.headers["Cache-Control"] = "public, max-age=600"
            response.body = jpeg
            return response
        }
        if route == "orig" {
            do {
                var response: Response
                if asset.mediaType == .video {
                    response = try await videoResponse(asset: asset, range: request.headers["range"])
                } else {
                    response = try await photoResponse(asset: asset, range: request.headers["range"])
                }
                response.headOnly = headOnly
                return response
            } catch {
                log("gallery original failed: \(error)")
                return Response(code: 500)
            }
        }
        return Response(code: 404)
    }

    private func parse(_ head: Data) -> Request? {
        guard let text = String(data: head, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let fields = first.split(separator: " ")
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

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        return Request(method: String(fields[0]).uppercased(), path: path, query: query, headers: headers)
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
        var headers = response.headers
        if response.fileURL == nil {
            headers["Content-Length"] = String(response.body.count)
        } else if headers["Content-Length"] == nil {
            headers["Content-Length"] = String(response.fileLength)
        }
        headers["Connection"] = "close"

        var head = "HTTP/1.1 \(response.code) \(response.reason)\r\n"
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"
        try await sendBody(connection, Data(head.utf8))
        guard !response.headOnly else { return }
        if let url = response.fileURL {
            try await streamFile(url, from: response.fileOffset, length: response.fileLength, to: connection)
        } else {
            try await sendBody(connection, response.body)
        }
    }

    private func sendBody(_ connection: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Send FIN, so a client that asked for `Connection: close` reads the last byte before the reset.
    private func finish(_ connection: NWConnection) async {
        let gate = OnceFlag()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in
                if gate.take() { continuation.resume() }
            })
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if gate.take() { continuation.resume() }
            }
        }
    }

    // MARK: - Original media

    private func photoResponse(asset: PHAsset, range: String?) async throws -> Response {
        let data = try await requestImageData(asset: asset)
        let resource = PHAssetResource.assetResources(for: asset).first
        let uti = resource?.uniformTypeIdentifier ?? ""
        let media = Self.imageMedia(data, uti: uti, name: resource?.originalFilename ?? "")
        let contentType = media.contentType
        let ext = media.ext
        let total = Int64(data.count)
        switch Self.selectRange(range, total: total) {
        case .invalid:
            var response = Response(code: 416)
            response.headers["Accept-Ranges"] = "bytes"
            response.headers["Content-Range"] = "bytes */\(total)"
            return response
        case .full:
            var response = Response()
            response.headers["Content-Type"] = contentType
            response.headers["Accept-Ranges"] = "bytes"
            response.headers["Cache-Control"] = "no-store"
            response.headers["X-Poki-Extension"] = ext
            response.body = data
            return response
        case .partial(let start, let end):
            let lower = Int(start)
            let upper = Int(end) + 1
            guard lower >= 0, upper <= data.count, lower < upper else {
                var response = Response(code: 416)
                response.headers["Accept-Ranges"] = "bytes"
                response.headers["Content-Range"] = "bytes */\(total)"
                return response
            }
            var response = Response(code: 206)
            response.headers["Content-Type"] = contentType
            response.headers["Accept-Ranges"] = "bytes"
            response.headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
            response.headers["Cache-Control"] = "no-store"
            response.headers["X-Poki-Extension"] = ext
            response.body = data.subdata(in: lower..<upper)
            return response
        }
    }

    private func videoResponse(asset: PHAsset, range: String?) async throws -> Response {
        let file = try await videoFile(for: asset)
        let total = file.size
        switch Self.selectRange(range, total: total) {
        case .invalid:
            var response = Response(code: 416)
            response.headers["Accept-Ranges"] = "bytes"
            response.headers["Content-Range"] = "bytes */\(total)"
            return response
        case .full:
            var response = Response()
            response.headers["Content-Type"] = file.contentType
            response.headers["Accept-Ranges"] = "bytes"
            response.headers["Cache-Control"] = "no-store"
            response.headers["X-Poki-Extension"] = file.ext
            response.fileURL = file.url
            response.fileOffset = 0
            response.fileLength = total
            return response
        case .partial(let start, let end):
            var response = Response(code: 206)
            response.headers["Content-Type"] = file.contentType
            response.headers["Accept-Ranges"] = "bytes"
            response.headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
            response.headers["Cache-Control"] = "no-store"
            response.headers["X-Poki-Extension"] = file.ext
            response.fileURL = file.url
            response.fileOffset = start
            response.fileLength = end - start + 1
            return response
        }
    }

    private func videoFile(for asset: PHAsset) async throws -> VideoFile {
        let key = asset.localIdentifier
        if let cached = cachedVideo(key), FileManager.default.fileExists(atPath: cached.url.path) {
            return cached
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: { $0.type == .video })
            ?? resources.first(where: { $0.type == .fullSizeVideo })
            ?? resources.first else {
            throw HTTPFailure("video resource missing")
        }

        let ext = Self.videoExtension(resource)
        let fileName = "\(Self.sanitizedFileName(key))-\(UUID().uuidString).\(ext)"
        let url = videoDirectory.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: videoDirectory, withIntermediateDirectories: true)
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            do {
                try await writeResource(resource, to: url, options: options)
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else { throw HTTPFailure("video is empty") }
            let cached = VideoFile(url: url, size: size,
                                   contentType: Self.videoContentType(resource.uniformTypeIdentifier),
                                   ext: ext)
            storeVideo(cached, key: key)
            return cached
        } catch {
            log("gallery video unavailable: \(error)")
            throw error
        }
    }

    private func cachedVideo(_ key: String) -> VideoFile? {
        videoLock.lock()
        defer { videoLock.unlock() }
        return videoFiles[key]
    }

    private func storeVideo(_ file: VideoFile, key: String) {
        videoLock.lock()
        if let old = videoFiles[key] {
            try? FileManager.default.removeItem(at: old.url)
        }
        videoFiles[key] = file
        videoOrder.removeAll { $0 == key }
        videoOrder.append(key)
        while videoOrder.count > Self.maxCachedVideos {
            let evicted = videoOrder.removeFirst()
            if let old = videoFiles.removeValue(forKey: evicted) {
                try? FileManager.default.removeItem(at: old.url)
            }
        }
        videoLock.unlock()
    }

    private func clearVideoCache() {
        videoLock.lock()
        let files = Array(videoFiles.values)
        videoFiles.removeAll()
        videoOrder.removeAll()
        videoLock.unlock()
        for file in files {
            try? FileManager.default.removeItem(at: file.url)
        }
        try? FileManager.default.removeItem(at: videoDirectory)
    }

    private func streamFile(_ url: URL, from offset: Int64, length: Int64, to connection: NWConnection) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if offset > 0 {
            try handle.seek(toOffset: UInt64(offset))
        }
        var remaining = length
        while remaining > 0 {
            let want = Int(min(Int64(Self.chunkSize), remaining))
            let data = try handle.read(upToCount: want) ?? Data()
            if data.isEmpty { break }
            try await sendBody(connection, data)
            remaining -= Int64(data.count)
        }
    }

    private func requestImageData(asset: PHAsset) async throws -> Data {
        let options = PHImageRequestOptions()
        options.version = .current
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .none

        let gate = OnceFlag()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
                if gate.take() {
                    continuation.resume(throwing: HTTPFailure("image data timed out"))
                }
            }
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                let info = info ?? [:]
                if let error = info[PHImageErrorKey] as? NSError {
                    if gate.take() { continuation.resume(throwing: error) }
                    return
                }
                if info[PHImageCancelledKey] != nil {
                    if gate.take() { continuation.resume(throwing: HTTPFailure("image request cancelled")) }
                    return
                }
                let degraded = (info[PHImageResultIsDegradedKey] as? Bool) ?? false
                if let data, !data.isEmpty, !degraded {
                    if gate.take() { continuation.resume(returning: data) }
                    return
                }
                if !degraded, gate.take() {
                    continuation.resume(throwing: HTTPFailure("image data unavailable"))
                }
            }
        }
    }

    private func writeResource(_ resource: PHAssetResource, to url: URL,
                               options: PHAssetResourceRequestOptions?) async throws {
        let gate = OnceFlag()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                guard gate.take() else { return }
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - Photos

    /// A thumbnail comes from the phone itself (`local`), so the grid never waits on iCloud; a
    /// preview may download the original when it is only in the cloud.
    ///
    /// A cached render shared by every connection asking for the same image. Requests past the
    /// gate wait their turn, so sixty tile loads move through PhotoKit eight at a time and a
    /// repeated request (a scroll back, the other phone's preview) is answered from memory.
    private func cachedJPEG(_ asset: PHAsset, max: Int, quality: CGFloat, local: Bool) async -> Data? {
        let key = "\(asset.localIdentifier)|\(max)|\(Int((quality * 100).rounded()))|\(local ? 1 : 0)"
        if let cached = imageCache.object(forKey: key as NSString) { return cached as Data }
        let identifier = asset.localIdentifier
        let task: Task<Data?, Never> = inflightLock.withLock { () -> Task<Data?, Never> in
            if let existing = inflight[key] { return existing }
            let created = Task<Data?, Never> {
                await imageGate.acquire()
                var data: Data?
                if let photo = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject {
                    data = await Self.jpeg(photo, max: max, quality: quality, local: local)
                }
                await imageGate.release()
                return data
            }
            inflight[key] = created
            return created
        }
        let data = await task.value
        inflightLock.withLock { inflight[key] = nil }
        if let data {
            imageCache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        }
        return data
    }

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
            options.version = .current
            options.isNetworkAccessAllowed = !local
            options.deliveryMode = local ? .fastFormat : .highQualityFormat
            options.resizeMode = .fast
            PHImageManager.default().requestImage(for: asset, targetSize: size,
                                                  contentMode: local ? .aspectFill : .aspectFit,
                                                  options: options) { image, info in
                if !local, info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                guard let image else {
                    finish(nil)
                    return
                }
                finish(renderUp(image).jpegData(compressionQuality: quality))
            }
        }
    }

    /// Bake the EXIF orientation into pixels, so a browser or a non-Apple decoder never shows a
    /// portrait photo sideways.
    private static func renderUp(_ image: UIImage) -> UIImage {
        if image.imageOrientation == .up { return image }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }

    // MARK: - Helpers

    private static func selectRange(_ header: String?, total: Int64) -> RangeSelection {
        guard let header, !header.trimmingCharacters(in: .whitespaces).isEmpty else { return .full }
        guard total > 0 else { return .invalid }
        let trimmed = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.hasPrefix("bytes=") else { return .invalid }
        let spec = String(trimmed.dropFirst("bytes=".count))
        guard let first = spec.split(separator: ",").first else { return .invalid }
        let parts = first.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .invalid }
        let startText = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let endText = String(parts[1]).trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let n = Int64(endText), n > 0 else { return .invalid }
            return .partial(start: max(0, total - n), end: total - 1)
        }
        guard let start = Int64(startText), start >= 0, start < total else { return .invalid }
        var end = total - 1
        if !endText.isEmpty {
            guard let value = Int64(endText), value >= start else { return .invalid }
            end = min(value, total - 1)
        }
        guard end >= start else { return .invalid }
        return .partial(start: start, end: end)
    }

    private static func hash(_ secret: String) -> String {
        SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func clamp(_ value: Int, low: Int, high: Int) -> Int {
        min(high, max(low, value))
    }

    private static func sanitizedFileName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        var result = ""
        for scalar in raw.unicodeScalars {
            if allowed.contains(scalar) {
                result.unicodeScalars.append(scalar)
            } else {
                result.append("_")
            }
        }
        return result.isEmpty ? "asset" : String(result.prefix(120))
    }

    private static func imageContentType(_ uti: String) -> String {
        switch uti.lowercased() {
        case "public.heic": return "image/heic"
        case "public.heif": return "image/heif"
        case "public.jpeg": return "image/jpeg"
        case "public.png": return "image/png"
        case "public.webp": return "image/webp"
        default: return "image/jpeg"
        }
    }

    /// The original resource name can describe an edited photo's old format. Trust the bytes the
    /// server is actually about to send, so a JPEG edit is not saved with a `.heic` extension.
    private static func imageMedia(_ data: Data, uti: String, name: String) -> (contentType: String, ext: String) {
        if data.count >= 3, data[0] == 0xFF, data[1] == 0xD8, data[2] == 0xFF {
            return ("image/jpeg", "jpg")
        }
        if data.count >= 4, data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 {
            return ("image/png", "png")
        }
        if data.count >= 12 {
            let riff = String(data: data.subdata(in: 0..<4), encoding: .ascii)
            let webp = String(data: data.subdata(in: 8..<12), encoding: .ascii)
            if riff == "RIFF", webp == "WEBP" {
                return ("image/webp", "webp")
            }
            let ftyp = String(data: data.subdata(in: 4..<8), encoding: .ascii)
            if ftyp == "ftyp" {
                let brand = String(data: data.subdata(in: 8..<12), encoding: .ascii) ?? ""
                if brand.hasPrefix("hei") || brand.hasPrefix("hev") {
                    return ("image/heic", "heic")
                }
                if brand == "mif1" || brand == "msf1" {
                    return ("image/heif", "heif")
                }
            }
        }
        return (imageContentType(uti), imageExtension(uti, name: name))
    }

    private static func imageExtension(_ uti: String, name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        switch uti.lowercased() {
        case "public.heic": return "heic"
        case "public.heif": return "heif"
        case "public.png": return "png"
        case "public.webp": return "webp"
        default: return "jpg"
        }
    }

    private static func videoContentType(_ uti: String) -> String {
        switch uti.lowercased() {
        case "com.apple.quicktime-movie": return "video/quicktime"
        case "public.mpeg-4": return "video/mp4"
        default: return "application/octet-stream"
        }
    }

    private static func videoExtension(_ resource: PHAssetResource) -> String {
        let ext = (resource.originalFilename as NSString).pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        switch resource.uniformTypeIdentifier.lowercased() {
        case "com.apple.quicktime-movie": return "mov"
        case "public.mpeg-4": return "mp4"
        default: return "mp4"
        }
    }

    private struct VideoFile {
        let url: URL
        let size: Int64
        let contentType: String
        let ext: String
    }
}

private struct HTTPFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A fixed number of render slots. A waiting request takes over the slot of the one that ends,
/// so the count never drifts above the limit.
private actor GalleryGate {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            active = max(0, active - 1)
        } else {
            waiters.removeFirst().resume()
        }
    }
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
