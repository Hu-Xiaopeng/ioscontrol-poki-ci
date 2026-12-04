import Foundation
import PokiCore
import Photos
import UIKit

/// Photo library tools: list albums, search assets, and return a thumbnail or a preview as JPEG.
/// They read the library directly (no screen read, no unlock) and answer with one JSON text block;
/// thumb and original also carry the JPEG as MCP image content.
enum PhotoTools {
    static let all: [HostTool] = [albums, search, thumb, thumbs, original, share, remove]

    // MARK: photo_albums

    private static let albums = HostTool(
        name: "photo_albums",
        description: "List the iPhone photo albums: the whole library, screenshots, favorites, videos, recent, and the person's own albums, with asset counts. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
    ) { _, _, _ in
        guard await access() else { return failure("photo access denied: allow Poki to see photos in iPhone Settings") }
        var rows: [[String: Any]] = []
        let smart: [(String, PHAssetCollectionSubtype)] = [
            ("全部照片", .smartAlbumUserLibrary),
            ("截图", .smartAlbumScreenshots),
            ("收藏", .smartAlbumFavorites),
            ("视频", .smartAlbumVideos),
            ("最近添加", .smartAlbumRecentlyAdded),
            ("实况", .smartAlbumLivePhotos)
        ]
        for (title, subtype) in smart {
            let collections = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
            guard let collection = collections.firstObject else { continue }
            rows.append([
                "id": collection.localIdentifier,
                "title": title,
                "kind": "smart",
                "count": PHAsset.fetchAssets(in: collection, options: nil).count
            ])
        }
        let userAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        userAlbums.enumerateObjects { collection, _, _ in
            rows.append([
                "id": collection.localIdentifier,
                "title": collection.localizedTitle ?? "未命名相册",
                "kind": "album",
                "count": PHAsset.fetchAssets(in: collection, options: nil).count
            ])
        }
        return answer(["ok": true, "kind": "photo_albums", "albums": rows,
                       "summary": "相册里有 \(rows.count) 个分类"])
    }

    // MARK: photo_search

    private static let search = HostTool(
        name: "photo_search",
        description: "Search the iPhone photo library, newest first. days limits the date range (default 30, 0 = all), kind is all/screenshot/favorite/video, album is an album title from photo_albums. Returns asset ids, dates, sizes and paging. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"days":{"type":"integer","minimum":0,"maximum":3650},"limit":{"type":"integer","minimum":1,"maximum":60},"offset":{"type":"integer","minimum":0,"maximum":10000},"kind":{"type":"string","enum":["all","screenshot","favorite","video"]},"album":{"type":"string"},"query":{"type":"string","maxLength":40,"description":"Content search on the phone: 美食/旅行/猫/夜景 and English labels. Uses an on-device Vision index; the first searches index the newest photos in the background."}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        guard await access() else { return failure("photo access denied: allow Poki to see photos in iPhone Settings") }
        let days = clamp(int(args["days"]) ?? 30, 0, 3650)
        let limit = clamp(int(args["limit"]) ?? 24, 1, 60)
        let offset = clamp(int(args["offset"]) ?? 0, 0, 10000)
        let kind = (args["kind"] as? String) ?? "all"
        let album = (args["album"] as? String) ?? ""
        let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if !query.isEmpty {
            let ids = await PhotoSemanticIndex.shared.assets(matching: query, days: days, limit: 600)
            let progress = await PhotoSemanticIndex.shared.progress()
            var matched: [PHAsset] = []
            if !ids.isEmpty {
                PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
                    switch kind {
                    case "screenshot" where !asset.mediaSubtypes.contains(.photoScreenshot): return
                    case "favorite" where !asset.isFavorite: return
                    case "video" where asset.mediaType != .video: return
                    default: break
                    }
                    matched.append(asset)
                }
            }
            matched.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
            // A first content search indexes in the background: zero results then means "not yet",
            // not "no match". Once the index is built, no match is a failure the caller can show.
            if matched.isEmpty, !progress.building {
                return failure("no photos match \"\(query)\" on this iPhone; try another word or a wider days range", code: "no_match")
            }
            var items: [[String: Any]] = []
            var index = min(offset, matched.count)
            while index < matched.count && items.count < limit {
                let asset = matched[index]
                items.append([
                    "id": asset.localIdentifier,
                    "date": iso(asset.creationDate ?? Date.distantPast),
                    "width": asset.pixelWidth,
                    "height": asset.pixelHeight,
                    "video": asset.mediaType == .video,
                    "duration": asset.duration,
                    "favorite": asset.isFavorite,
                    "screenshot": asset.mediaSubtypes.contains(.photoScreenshot)
                ])
                index += 1
            }
            return answer([
                "ok": true, "kind": "photo_search", "query": query, "total": matched.count,
                "offset": offset, "next": index, "items": items,
                "indexed": progress.indexed, "building": progress.building,
                "summary": progress.building
                    ? "按内容找到 \(matched.count) 张；正在后台建立索引（已索引 \(progress.indexed) 张），稍等会有更多"
                    : "按内容找到 \(matched.count) 张，本次返回 \(items.count) 张"
            ])
        }

        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var predicates: [NSPredicate] = []
        if days > 0 {
            let since = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date.distantPast
            predicates.append(NSPredicate(format: "creationDate >= %@", since as NSDate))
        }
        switch kind {
        case "screenshot":
            predicates.append(NSPredicate(format: "mediaSubtypes & %d != 0", Int(PHAssetMediaSubtype.photoScreenshot.rawValue)))
        case "favorite":
            predicates.append(NSPredicate(format: "isFavorite == true"))
        case "video":
            predicates.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue))
        default:
            break
        }
        if !predicates.isEmpty {
            options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        }

        var collection: PHAssetCollection?
        if !album.isEmpty {
            let user = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            user.enumerateObjects { candidate, _, stop in
                if candidate.localizedTitle == album {
                    collection = candidate
                    stop.pointee = true
                }
            }
            if collection == nil {
                return failure("no photo album named \"\(album)\"", code: "no_match")
            }
        }
        let result: PHFetchResult<PHAsset> = collection.map { PHAsset.fetchAssets(in: $0, options: options) }
            ?? PHAsset.fetchAssets(with: options)

        var items: [[String: Any]] = []
        var index = offset
        while index < result.count && items.count < limit {
            let asset = result.object(at: index)
            items.append([
                "id": asset.localIdentifier,
                "date": iso(asset.creationDate ?? Date.distantPast),
                "width": asset.pixelWidth,
                "height": asset.pixelHeight,
                "video": asset.mediaType == .video,
                "duration": asset.duration,
                "favorite": asset.isFavorite,
                "screenshot": asset.mediaSubtypes.contains(.photoScreenshot)
            ])
            index += 1
        }
        return answer([
            "ok": true, "kind": "photo_search", "total": result.count,
            "offset": offset, "next": index, "items": items,
            "summary": "找到 \(result.count) 张，本次返回 \(items.count) 张"
        ])
    }

    // MARK: photo_thumb

    private static let thumb = HostTool(
        name: "photo_thumb",
        description: "Return one photo as a small JPEG (default 300 px on the long side) for a grid. id comes from photo_search. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"size":{"type":"integer","minimum":80,"maximum":800}},"required":["id"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        guard let id = args["id"] as? String, !id.isEmpty else { return failure("id is empty") }
        let size = clamp(int(args["size"]) ?? 300, 80, 800)
        guard await access() else { return failure("photo access denied: allow Poki to see photos in iPhone Settings") }
        guard let asset = asset(id) else { return failure("photo not found: \(id)") }
        guard let image = await image(asset, max: size, mode: .aspectFill) else {
            return failure("could not read the photo")
        }
        return PokiCore.ToolAnswer(
            text: text(["ok": true, "kind": "photo_thumb", "id": id,
                        "width": Int(image.size.width), "height": Int(image.size.height),
                        "summary": "缩略图 \(Int(image.size.width))×\(Int(image.size.height))"]),
            jpeg: image.jpegData(compressionQuality: 0.7),
            isError: false
        )
    }

    // MARK: photo_thumbs

    private static let thumbs = HostTool(
        name: "photo_thumbs",
        description: "Return local thumbnails for up to 60 asset IDs from photo_search, in request order. Every requested id keeps its slot: ready items point at an image block through imageIndex, and cloud/missing/timeout items carry a status instead of an image. A batch where no image could be read answers ok=false. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"ids":{"type":"array","items":{"type":"string","minLength":1},"minItems":1,"maxItems":60},"size":{"type":"integer","minimum":40,"maximum":160}},"required":["ids"],"additionalProperties":false}"#
    ) { arguments, _, timeLeft in
        let args = parse(arguments)
        guard let ids = args["ids"] as? [String], (1...60).contains(ids.count),
              ids.allSatisfy({ !$0.isEmpty }) else { return failure("ids must contain 1 to 60 photo IDs") }
        let size = clamp(int(args["size"]) ?? 160, 40, 160)
        let deadline = ProcessInfo.processInfo.systemUptime + min(12, max(3, timeLeft ?? 12))
        // A batch never opens a permission prompt that could outlive its request.
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            return failure("photo access denied: allow Poki to see photos in iPhone Settings")
        }
        // Six PhotoKit requests at a time: a 60-tile first screen arrives in about ten waves
        // instead of sixty requests competing for the image pipeline.
        let concurrent = 6
        var results = Array(repeating: PhotoResult.timeout, count: ids.count)
        var next = 0
        await withTaskGroup(of: (Int, PhotoResult).self) { group in
            while next < min(concurrent, ids.count) {
                let index = next
                let id = ids[index]
                group.addTask {
                    guard let photo = asset(id) else { return (index, .missing) }
                    return (index, await request(photo, max: size, mode: .aspectFill, network: false, deadline: deadline))
                }
                next += 1
            }
            while let finished = await group.next() {
                results[finished.0] = finished.1
                if next < ids.count {
                    let follow = next
                    let id = ids[follow]
                    group.addTask {
                        guard let photo = asset(id) else { return (follow, .missing) }
                        return (follow, await request(photo, max: size, mode: .aspectFill, network: false, deadline: deadline))
                    }
                    next += 1
                }
            }
        }
        var images: [ToolImage] = []
        var rows: [[String: Any]] = []
        for (id, result) in zip(ids, results) {
            var row: [String: Any] = ["id": id, "status": result.status]
            if case .jpeg(let data, _, _) = result {
                row["imageIndex"] = images.count
                images.append(ToolImage(jpeg: data))
            }
            rows.append(row)
        }
        guard !images.isEmpty else {
            return failure("no thumbnails could be read for the \(ids.count) requested photos; the library may be empty, iCloud-only or access was revoked", code: "no_match")
        }
        return PokiCore.ToolAnswer(text: text(["ok": true, "kind": "photo_thumbs", "count": rows.count,
                                               "ready": images.count, "items": rows]),
                                   images: images, isError: false)
    }

    // MARK: photo_original

    private static let original = HostTool(
        name: "photo_original",
        description: "Return one photo as a larger JPEG (default 1600 px on the long side) for a full-screen preview or saving on the other device. id comes from photo_search. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"max":{"type":"integer","minimum":400,"maximum":4096}},"required":["id"],"additionalProperties":false}"#
    ) { arguments, _, timeLeft in
        let args = parse(arguments)
        guard let id = args["id"] as? String, !id.isEmpty else { return failure("id is empty") }
        let max = clamp(int(args["max"]) ?? 1600, 400, 4096)
        guard await access() else { return failure("photo access denied: allow Poki to see photos in iPhone Settings") }
        guard let asset = asset(id) else { return failure("photo not found: \(id)") }
        let deadline = ProcessInfo.processInfo.systemUptime + min(25, Swift.max(0, timeLeft ?? 25))
        let result = await request(asset, max: max, mode: .aspectFit, network: true, deadline: deadline)
        guard case .jpeg(let data, let width, let height) = result else {
            return failure("could not open photo: \(result.status)")
        }
        return PokiCore.ToolAnswer(
            text: text(["ok": true, "kind": "photo_original", "id": id,
                        "width": width, "height": height, "summary": "原图预览 \(width)×\(height)"]),
            jpeg: data,
            isError: false
        )
    }

    // MARK: photo_share

    private static let share = HostTool(
        name: "photo_share",
        description: "Present the iPhone share sheet for one photo. The owner chooses the destination app and contact. Returns state=share_sheet_opened; it does not claim the photo was sent. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"}},"required":["id"],"additionalProperties":false}"#
    ) { arguments, _, timeLeft in
        let args = parse(arguments)
        guard let id = args["id"] as? String, !id.isEmpty else { return failure("id is empty") }
        guard await access() else { return failure("photo access denied: allow Poki to see photos in iPhone Settings") }
        guard let asset = asset(id) else { return failure("photo not found: \(id)") }
        guard asset.mediaType == .image else {
            return failure("photo_share currently supports images, not videos")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + min(25, Swift.max(0, timeLeft ?? 25))
        let result = await request(asset, max: 2048, mode: .aspectFit, network: true, deadline: deadline)
        guard case .jpeg(let data, _, _) = result, let image = UIImage(data: data) else {
            return failure("could not prepare the photo: \(result.status)")
        }
        let opened = await MainActor.run { () -> Bool in
            guard let scene = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive }),
                  let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
                return false
            }
            var top = root
            while let presented = top.presentedViewController { top = presented }
            let controller = UIActivityViewController(activityItems: [image], applicationActivities: nil)
            if let popover = controller.popoverPresentationController {
                popover.sourceView = top.view
                popover.sourceRect = CGRect(
                    x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
            top.present(controller, animated: true)
            return true
        }
        guard opened else {
            return failure("Poki is not in the foreground; bring Poki forward and retry")
        }
        return answer([
            "ok": true, "kind": "photo_share", "state": "share_sheet_opened", "id": id,
            "summary": "已打开 iPhone 分享面板，请选择 App 和联系人；尚未发送",
        ])
    }

    // MARK: photo_delete

    private static let remove = HostTool(
        name: "photo_delete",
        description: "Delete one photo or video from the iPhone library by id. iOS may show its own deletion confirmation. Returns state=deleted only after PhotoKit reports success; it never claims deletion before that. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"}},"required":["id"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        guard let id = args["id"] as? String, !id.isEmpty else { return failure("id is empty") }
        guard await access() else { return failure("photo access denied: allow Poki to see photos in iPhone Settings") }
        guard let asset = asset(id) else { return failure("photo not found: \(id)") }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.deleteAssets([asset] as NSArray)
                }) { success, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if success {
                        continuation.resume(returning: ())
                    } else {
                        continuation.resume(throwing: NSError(
                            domain: "PokiPhotos", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Photos refused the deletion"]))
                    }
                }
            }
        } catch {
            return failure("could not delete photo: \(error.localizedDescription)")
        }
        return answer([
            "ok": true, "kind": "photo_delete", "state": "deleted", "id": id,
            "summary": "已从 iPhone 相册删除照片/视频",
        ])
    }

    // MARK: helpers

    private static func access() async -> Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited:
            return true
        case .notDetermined:
            let status = await withCheckedContinuation { continuation in
                PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                    continuation.resume(returning: status)
                }
            }
            return status == .authorized || status == .limited
        default:
            return false
        }
    }

    private static func asset(_ id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    private enum PhotoResult: Sendable {
        case jpeg(Data, Int, Int), cloud, missing, timeout, failed

        var status: String {
            switch self {
            case .jpeg: return "ready"
            case .cloud: return "cloud"
            case .missing: return "missing"
            case .timeout: return "timeout"
            case .failed: return "failed"
            }
        }
    }

    /// PhotoKit can invoke its callback before returning the request ID.
    private final class PhotoRequest: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<PhotoResult, Never>?
        private var id: PHImageRequestID?
        private var result: PhotoResult?
        private var shouldCancel = false

        func begin(_ waiter: CheckedContinuation<PhotoResult, Never>) -> Bool {
            lock.lock()
            if let result {
                lock.unlock()
                waiter.resume(returning: result)
                return false
            }
            continuation = waiter
            lock.unlock()
            return true
        }

        func attach(_ id: PHImageRequestID) {
            lock.lock()
            if result == nil { self.id = id }
            let cancel = shouldCancel
            lock.unlock()
            if cancel { PHImageManager.default().cancelImageRequest(id) }
        }

        func finish(_ value: PhotoResult, cancel: Bool = false) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = value
            shouldCancel = cancel
            let waiter = continuation
            continuation = nil
            let id = self.id
            lock.unlock()
            waiter?.resume(returning: value)
            if cancel, let id { PHImageManager.default().cancelImageRequest(id) }
        }
    }

    private static func request(_ asset: PHAsset, max: Int, mode: PHImageContentMode,
                                network: Bool, deadline: TimeInterval) async -> PhotoResult {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining.isFinite, remaining > 0 else { return .timeout }
        let state = PhotoRequest()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                guard state.begin(waiter) else { return }
                DispatchQueue.global().asyncAfter(deadline: .now() + remaining) { [weak state] in
                    state?.finish(.timeout, cancel: true)
                }
                let options = PHImageRequestOptions()
                options.isNetworkAccessAllowed = network
                options.deliveryMode = network ? .highQualityFormat : .fastFormat
                options.resizeMode = .fast
                let id = PHImageManager.default().requestImage(
                    for: asset, targetSize: CGSize(width: max, height: max), contentMode: mode, options: options
                ) { image, info in
                    if info?[PHImageCancelledKey] as? Bool == true { state.finish(.timeout); return }
                    if !network, info?[PHImageResultIsInCloudKey] as? Bool == true,
                       image == nil { state.finish(.cloud); return }
                    if info?[PHImageErrorKey] != nil { state.finish(.failed); return }
                    if network, info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                    if let image, let data = image.jpegData(compressionQuality: network ? 0.8 : 0.5) {
                        state.finish(.jpeg(data, Int(image.size.width), Int(image.size.height)))
                    } else {
                        state.finish(.failed)
                    }
                }
                state.attach(id)
            }
        } onCancel: {
            state.finish(.timeout, cancel: true)
        }
    }

    private static func image(_ asset: PHAsset, max: Int, mode: PHImageContentMode) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            var resumed = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: max, height: max),
                contentMode: mode,
                options: options
            ) { image, info in
                guard !resumed else { return }
                if let degraded = info?[PHImageResultIsDegradedKey] as? Bool, degraded { return }
                resumed = true
                continuation.resume(returning: image)
            }
        }
    }

    private static func parse(_ arguments: String) -> [String: Any] {
        (arguments.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
    }

    private static func text(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
    }

    private static func answer(_ object: [String: Any]) -> PokiCore.ToolAnswer {
        PokiCore.ToolAnswer(text: text(object), jpeg: nil, isError: false)
    }

    private static func failure(_ message: String, code: String? = nil) -> PokiCore.ToolAnswer {
        var object: [String: Any] = ["ok": false, "error": message]
        if let code { object["code"] = code }
        return PokiCore.ToolAnswer(text: text(object), jpeg: nil, isError: true)
    }

    private static func int(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let n = value as? Double { return Int(n) }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func clamp(_ value: Int, _ low: Int, _ high: Int) -> Int {
        min(max(value, low), high)
    }

    private static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
