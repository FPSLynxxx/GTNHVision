import Foundation
import SwiftUI
import UIKit

/// Lightweight two-tier PNG cache (bounded in-memory `NSCache<NSString, UIImage>` + disk cache in `Library/Caches`)
/// for instant WAILA tooltip & custom image rendering without ever bloating `UserDefaults` or decoding on the main thread.
@MainActor
final class WMImageCache: ObservableObject {
    static let shared = WMImageCache()

    private let memoryCache = NSCache<NSString, UIImage>()
    private let cacheDirectory: URL
    private let maxDiskFiles: Int
    private let diskQueue = DispatchQueue(label: "com.picode.gtnhvision.wmimagecache.disk", qos: .utility)
    private var generations: [String: UInt64] = [:]
    private var removedKeys: Set<String> = []
    private var cachedSafeKeys: Set<String> = []
    /// Bumped whenever an entry updates so `WMCachedImageView` refreshes smoothly.
    @Published private(set) var revision: Int = 0

    init(directory: URL? = nil, maxMemoryCount: Int = 64, maxDiskFiles: Int = 128) {
        self.maxDiskFiles = max(16, maxDiskFiles)
        memoryCache.countLimit = maxMemoryCount
        memoryCache.totalCostLimit = 32 * 1024 * 1024 // 32 MB decoded image budget

        if let directory {
            self.cacheDirectory = directory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheDirectory = base.appendingPathComponent("GTNHVision/WMPngCache", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    private func bumpGeneration(for safeKey: String) -> UInt64 {
        let next = (generations[safeKey] ?? 0) &+ 1
        generations[safeKey] = next
        return next
    }

    nonisolated private static func decodedByteCost(for image: UIImage) -> Int {
        let w = max(1, Int(image.size.width * image.scale))
        let h = max(1, Int(image.size.height * image.scale))
        return w * h * 4
    }

    /// Returns a memory-cached `UIImage` immediately, or loads it from disk cache if present.
    func image(forKey key: String) -> UIImage? {
        let safeKey = Self.sanitizedKey(key)
        if removedKeys.contains(safeKey) {
            return nil
        }
        if let cached = memoryCache.object(forKey: safeKey as NSString) {
            return cached
        }
        let url = fileURL(forSafeKey: safeKey)
        let data: Data? = diskQueue.sync {
            try? Data(contentsOf: url)
        }
        guard let data, let img = UIImage(data: data) else {
            return nil
        }
        memoryCache.setObject(img, forKey: safeKey as NSString, cost: Self.decodedByteCost(for: img))
        cachedSafeKeys.insert(safeKey)
        return img
    }

    /// Stores raw PNG bytes in memory and asynchronously persists them to the disk cache.
    @discardableResult
    func store(pngData: Data, forKey key: String) -> UIImage? {
        guard !pngData.isEmpty, let img = UIImage(data: pngData) else { return nil }
        let safeKey = Self.sanitizedKey(key)
        _ = bumpGeneration(for: safeKey)
        removedKeys.remove(safeKey)
        cachedSafeKeys.insert(safeKey)
        memoryCache.setObject(img, forKey: safeKey as NSString, cost: Self.decodedByteCost(for: img))
        let url = fileURL(forSafeKey: safeKey)
        let dir = cacheDirectory
        let limit = maxDiskFiles

        diskQueue.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? pngData.write(to: url, options: .atomic)
            Self.pruneDiskCacheIfNeeded(in: dir, maxFiles: limit)
        }
        revision &+= 1
        return img
    }

    /// Decodes a base64-encoded PNG off the main thread, caches the resulting `UIImage` + disk file, and notifies listeners.
    func store(base64: String, forKey key: String) {
        let trimmed = base64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let safeKey = Self.sanitizedKey(key)
        let token = bumpGeneration(for: safeKey)
        let url = fileURL(forSafeKey: safeKey)
        let dir = cacheDirectory
        let limit = maxDiskFiles

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let data = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters),
                  let img = UIImage(data: data) else { return }
            let cost = Self.decodedByteCost(for: img)
            await MainActor.run { [weak self] in
                guard let self, self.generations[safeKey] == token else { return }
                self.removedKeys.remove(safeKey)
                self.cachedSafeKeys.insert(safeKey)
                self.memoryCache.setObject(img, forKey: safeKey as NSString, cost: cost)
                self.revision &+= 1
                self.diskQueue.async {
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try? data.write(to: url, options: .atomic)
                    Self.pruneDiskCacheIfNeeded(in: dir, maxFiles: limit)
                }
            }
        }
    }

    /// Synchronous helper for tests or small immediate writes when data is already in memory.
    @discardableResult
    func storeBase64Sync(_ base64: String, forKey key: String) -> UIImage? {
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return nil }
        return store(pngData: data, forKey: key)
    }

    func remove(forKey key: String) {
        let safeKey = Self.sanitizedKey(key)
        _ = bumpGeneration(for: safeKey)
        removedKeys.insert(safeKey)
        cachedSafeKeys.remove(safeKey)
        memoryCache.removeObject(forKey: safeKey as NSString)
        let url = fileURL(forSafeKey: safeKey)
        diskQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
        revision &+= 1
    }

    /// Removes cached memory & disk PNGs whose keys are no longer referenced by any open window or saved preset.
    func pruneUnused(keeping activeKeys: Set<String>) {
        let safeAllowed = Set(activeKeys.map(Self.sanitizedKey))
        let staleMemoryKeys = cachedSafeKeys.filter { !safeAllowed.contains($0) }
        for stale in staleMemoryKeys {
            _ = bumpGeneration(for: stale)
            removedKeys.insert(stale)
            cachedSafeKeys.remove(stale)
            memoryCache.removeObject(forKey: stale as NSString)
        }
        let dir = cacheDirectory
        diskQueue.async {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for file in files where file.pathExtension == "png" {
                let stem = file.deletingPathExtension().lastPathComponent
                if !safeAllowed.contains(stem) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
        if !staleMemoryKeys.isEmpty {
            revision &+= 1
        }
    }

    private func fileURL(forSafeKey safeKey: String) -> URL {
        cacheDirectory.appendingPathComponent("\(safeKey).png")
    }

    private static func sanitizedKey(_ key: String) -> String {
        let cleaned = key
            .replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
            .drop(while: { $0 == "." })
        return cleaned.isEmpty ? "img" : String(cleaned)
    }

    nonisolated private static func pruneDiskCacheIfNeeded(in dir: URL, maxFiles: Int) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let pngs = files.filter { $0.pathExtension == "png" }
        guard pngs.count > maxFiles else { return }
        let sorted = pngs.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
        for stale in sorted.prefix(pngs.count - maxFiles) {
            try? FileManager.default.removeItem(at: stale)
        }
    }
}

/// Reusable SwiftUI renderer for lightweight cached PNGs (WAILA tooltips, icons, live snapshots).
struct WMCachedImageView: View {
    let cacheKey: String
    var fallbackBase64: String? = nil
    var crispPixelArt: Bool = true
    var cornerRadius: CGFloat = 12
    @ObservedObject var cache: WMImageCache = .shared

    var body: some View {
        let _ = cache.revision
        let hasFallback = !(fallbackBase64?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        Group {
            if let uiImage = cache.image(forKey: cacheKey) {
                Image(uiImage: uiImage)
                    .interpolation(crispPixelArt ? .none : .high)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay {
                        if hasFallback {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "photo")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .task(id: cacheKey) {
                        if let b64 = fallbackBase64, !b64.isEmpty {
                            cache.store(base64: b64, forKey: cacheKey)
                        }
                    }
            }
        }
    }
}
