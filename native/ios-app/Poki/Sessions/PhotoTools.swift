import Foundation
import PokiCore
import Photos
import UIKit

/// Photo library tools: list albums, search assets, and return a thumbnail or a preview as JPEG.
/// They read the library directly (no screen read, no unlock) and answer with one JSON text block;
/// thumb and original also carry the JPEG as MCP image content.
enum PhotoTools {
    static let all: [HostTool] = [albums, search, thumb, original]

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
        schemaJSON: #"{"type":"object","properties":{"days":{"type":"integer","minimum":0,"maximum":3650},"limit":{"type":"integer","minimum":1,"maximum":60},"offset":{"type":"integer","minimum":0,"maximum":10000},"kind":{"type":"string","enum":["all","screenshot","favorite","video"]},"album":{"type":"string"}},"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        guard await access() else { return failure("photo access denied: allow Poki to see photos in iPhone Settings") }
        let days = clamp(int(args["days"]) ?? 30, 0, 3650)
        let limit = clamp(int(args["limit"]) ?? 24, 1, 60)
        let offset = clamp(int(args["offset"]) ?? 0, 0, 10000)
        let kind = (args["kind"] as? String) ?? "all"
        let album = (args["album"] as? String) ?? ""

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
                collection = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumUserLibrary, options: nil).firstObject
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

    // MARK: photo_original

    private static let original = HostTool(
        name: "photo_original",
        description: "Return one photo as a larger JPEG (default 1600 px on the long side) for a full-screen preview or saving on the other device. id comes from photo_search. No screen read and no unlock.",
        schemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"max":{"type":"integer","minimum":400,"maximum":4096}},"required":["id"],"additionalProperties":false}"#
    ) { arguments, _, _ in
        let args = parse(arguments)
        guard let id = args["id"] as? String, !id.isEmpty else { return failure("id is empty") }
        let max = clamp(int(args["max"]) ?? 1600, 400, 4096)
        guard await access() else { return failure("photo access denied: allow Poki to see photos in iPhone Settings") }
        guard let asset = asset(id) else { return failure("photo not found: \(id)") }
        guard let image = await image(asset, max: max, mode: .aspectFit) else {
            return failure("could not read the photo")
        }
        return PokiCore.ToolAnswer(
            text: text(["ok": true, "kind": "photo_original", "id": id,
                        "width": Int(image.size.width), "height": Int(image.size.height),
                        "summary": "原图预览 \(Int(image.size.width))×\(Int(image.size.height))"]),
            jpeg: image.jpegData(compressionQuality: 0.8),
            isError: false
        )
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

    private static func failure(_ message: String) -> PokiCore.ToolAnswer {
        PokiCore.ToolAnswer(text: text(["ok": false, "error": message]), jpeg: nil, isError: true)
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
