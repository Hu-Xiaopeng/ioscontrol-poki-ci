import Foundation
import Photos
import UIKit
import Vision

/// On-device content search for the photo library.
///
/// The Photos app's own search index is private: PhotoKit only exposes assets, albums and
/// metadata. This builds a small index of our own by classifying thumbnails with Vision, and
/// keeps it next to the app's data so later searches are instant. Nothing leaves the phone.
actor PhotoSemanticIndex {
    static let shared = PhotoSemanticIndex()

    private var labels: [String: [String]] = [:]
    private var loaded = false
    private var building = false
    private var dirty = false
    private var scanned = 0

    private static let batch = 24
    private static let concurrency = 3
    private static let maxAssets = 4000

    /// The Chinese words a person uses, mapped to the English labels Vision returns.
    private static let concepts: [String: [String]] = [
        "美食": ["food", "dish", "cuisine", "meal", "restaurant", "dessert", "fast food", "pizza", "noodles", "sushi", "baked goods"],
        "吃饭": ["food", "dish", "meal", "restaurant"],
        "菜": ["food", "dish", "cuisine", "vegetable"],
        "咖啡": ["coffee", "cafe", "espresso", "latte"],
        "旅行": ["beach", "mountain", "landscape", "sky", "ocean", "lake", "landmark", "sunset", "forest", "river", "city", "travel", "scenery"],
        "旅游": ["beach", "mountain", "landscape", "sky", "ocean", "lake", "landmark", "sunset", "forest", "river", "city", "scenery"],
        "风景": ["landscape", "scenery", "mountain", "beach", "sky", "lake", "forest", "sunset"],
        "海": ["ocean", "beach", "sea", "coast", "water", "wave"],
        "山": ["mountain", "hill", "valley", "peak"],
        "花": ["flower", "plant", "garden", "blossom"],
        "猫": ["cat", "kitten"],
        "狗": ["dog", "puppy"],
        "动物": ["animal", "pet", "cat", "dog", "bird", "wildlife"],
        "夜景": ["night", "cityscape", "skyline", "sky", "lights"],
        "天空": ["sky", "cloud", "sunset", "sunrise"],
        "建筑": ["building", "architecture", "house", "bridge", "tower"],
        "车": ["car", "vehicle", "automobile", "motorcycle", "bicycle"],
        "人": ["person", "people", "face", "portrait", "selfie"],
        "自拍": ["selfie", "face", "portrait", "person"],
        "截图": ["screenshot", "text", "document"],
    ]

    // MARK: - Search

    /// Asset identifiers that match `query`, newest first. Builds a slice of the index when needed.
    func assets(matching query: String, days: Int, limit: Int) async -> [String] {
        loadIfNeeded()
        await build(deadline: Date().addingTimeInterval(6))
        let terms = Self.terms(for: query)
        guard !terms.isEmpty else { return [] }
        let since = days > 0 ? Calendar.current.date(byAdding: .day, value: -days, to: Date()) : nil
        let ids = labels.compactMap { id, assetLabels -> String? in
            assetLabels.contains { label in terms.contains { label.contains($0) || $0.contains(label) } } ? id : nil
        }
        guard !ids.isEmpty else { return [] }
        var matched: [(String, Date)] = []
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
            let date = asset.creationDate ?? Date.distantPast
            if let since, date < since { return }
            matched.append((asset.localIdentifier, date))
        }
        return matched.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }

    /// How much of the library is indexed, for the client to explain a partial result.
    func progress() -> (indexed: Int, scanned: Int, building: Bool) {
        loadIfNeeded()
        return (labels.count, scanned, building)
    }

    /// True when `query` needs the label index at all (Chinese concepts or an English word).
    static func needsIndex(_ query: String) -> Bool {
        !terms(for: query).isEmpty
    }

    static func terms(for query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return [] }
        var terms: [String] = []
        for (word, english) in concepts where trimmed.contains(word) {
            terms.append(contentsOf: english)
        }
        if terms.isEmpty, trimmed.count > 1, trimmed.allSatisfy({ $0.isASCII }) {
            terms.append(trimmed)
        }
        return Array(Set(terms))
    }

    // MARK: - Building

    private func build(deadline: Date) async {
        guard !building else { return }
        building = true
        defer { building = false }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        let result = PHAsset.fetchAssets(with: options)
        var pending: [PHAsset] = []
        let upper = min(result.count, Self.maxAssets)
        var index = 0
        while index < upper && pending.count < Self.batch && Date() < deadline {
            let asset = result.object(at: index)
            index += 1
            if labels[asset.localIdentifier] == nil { pending.append(asset) }
        }
        guard !pending.isEmpty else { return }
        scanned = max(scanned, index)

        var additions: [String: [String]] = [:]
        await withTaskGroup(of: (String, [String])?.self) { group in
            var next = 0
            while next < min(Self.concurrency, pending.count) {
                let asset = pending[next]
                next += 1
                group.addTask { await Self.classify(asset) }
            }
            while let finished = await group.next() {
                if let finished { additions[finished.0] = finished.1 }
                if next < pending.count {
                    let asset = pending[next]
                    next += 1
                    group.addTask { await Self.classify(asset) }
                }
            }
        }
        for (id, assetLabels) in additions { labels[id] = assetLabels }
        dirty = true
        save()
    }

    private static func classify(_ asset: PHAsset) async -> (String, [String])? {
        guard let image = await thumbnail(asset) else { return (asset.localIdentifier, []) }
        let request = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return (asset.localIdentifier, [])
        }
        let observations = (request.results ?? [])
            .filter { $0.confidence >= 0.35 }
            .prefix(6)
            .map { $0.identifier.lowercased() }
        return (asset.localIdentifier, Array(observations))
    }

    private static func thumbnail(_ asset: PHAsset) async -> CGImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = false
            options.deliveryMode = .fastFormat
            options.resizeMode = .fast
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 224, height: 224),
                                                  contentMode: .aspectFill, options: options) { image, _ in
                continuation.resume(returning: image?.cgImage)
            }
        }
    }

    // MARK: - Storage

    private static var file: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("photo-labels.json")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: Self.file),
              let stored = try? JSONDecoder().decode([String: [String]].self, from: data) else { return }
        labels = stored
    }

    private func save() {
        guard dirty, let data = try? JSONEncoder().encode(labels) else { return }
        dirty = false
        let target = Self.file
        DispatchQueue.global(qos: .utility).async { try? data.write(to: target, options: .atomic) }
    }
}
