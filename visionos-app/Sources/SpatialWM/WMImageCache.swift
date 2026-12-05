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

    /// Returns a memory-cached `UIImage` immediately, or loads it from disk cache if present.
    func image(forKey key: String) -> UIImage? {
        let safeKey = Self.sanitizedKey(key)
        if let cached = memoryCache.object(forKey: safeKey as NSString) {
            return cached
        }
        let url = fileURL(forSafeKey: safeKey)
        guard let data = try? Data(contentsOf: url), let img = UIImage(data: data) else {
            return nil
        }
        memoryCache.setObject(img, forKey: safeKey as NSString, cost: data.count)
        return img
    }

    /// Stores raw PNG bytes in memory and asynchronously persists them to the disk cache.
    @discardableResult
    func store(pngData: Data, forKey key: String) -> UIImage? {
        guard !pngData.isEmpty, let img = UIImage(data: pngData) else { return nil }
        let safeKey = Self.sanitizedKey(key)
        memoryCache.setObject(img, forKey: safeKey as NSString, cost: pngData.count)
        let url = fileURL(forSafeKey: safeKey)
        let dir = cacheDirectory
        let limit = maxDiskFiles

        Task.detached(priority: .utility) {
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
        let url = fileURL(forSafeKey: safeKey)
        let dir = cacheDirectory
        let limit = maxDiskFiles

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let data = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters),
                  let img = UIImage(data: data) else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            Self.pruneDiskCacheIfNeeded(in: dir, maxFiles: limit)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.memoryCache.setObject(img, forKey: safeKey as NSString, cost: data.count)
                self.revision &+= 1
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
        memoryCache.removeObject(forKey: safeKey as NSString)
        let url = fileURL(forSafeKey: safeKey)
        try? FileManager.default.removeItem(at: url)
        revision &+= 1
    }

    /// Removes cached disk PNGs whose keys are no longer referenced by any open window or saved preset.
    func pruneUnused(keeping activeKeys: Set<String>) {
        let safeAllowed = Set(activeKeys.map(Self.sanitizedKey))
        let dir = cacheDirectory
        Task.detached(priority: .utility) {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for file in files where file.pathExtension == "png" {
                let stem = file.deletingPathExtension().lastPathComponent
                if !safeAllowed.contains(stem) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    private func fileURL(forSafeKey safeKey: String) -> URL {
        cacheDirectory.appendingPathComponent("\(safeKey).png")
    }

    private static func sanitizedKey(_ key: String) -> String {
        let cleaned = key.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        return cleaned.isEmpty ? "img" : cleaned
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
                        ProgressView()
                            .controlSize(.small)
                    }
                    .onAppear {
                        if let b64 = fallbackBase64, !b64.isEmpty {
                            cache.store(base64: b64, forKey: cacheKey)
                        }
                    }
            }
        }
    }
}
