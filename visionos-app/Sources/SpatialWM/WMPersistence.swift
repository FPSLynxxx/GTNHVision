import Foundation

/// Single atomic, versioned JSON persistence store for `WMStore` (`Application Support/GTNHVision/wm_state_v2.json`).
/// Replaces scattered `UserDefaults` keys with clean schema versioning, zero base64 PNG bloat, and safe atomic writes.
final class WMPersistence {
    private static let ioQueue = DispatchQueue(label: "com.picode.gtnhvision.wmpersistence", qos: .utility)

    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base
                .appendingPathComponent("GTNHVision", isDirectory: true)
                .appendingPathComponent("wm_state_v2.json")
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        return enc
    }

    private static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    func load() -> WMPersistedStateV2? {
        let url = fileURL
        return Self.ioQueue.sync {
            guard let data = try? Data(contentsOf: url),
                  let state = try? Self.makeDecoder().decode(WMPersistedStateV2.self, from: data) else {
                return nil
            }
            return state
        }
    }

    @discardableResult
    func save(_ state: WMPersistedStateV2) -> Bool {
        var sanitized = state
        sanitized.schemaVersion = WMPersistedStateV2.currentSchemaVersion
        for (modeKey, snap) in sanitized.modeSnapshots {
            sanitized.modeSnapshots[modeKey] = snap.strippingInlineImageData()
        }
        sanitized.presets = sanitized.presets.map { preset in
            var copy = preset
            copy.snapshot = preset.snapshot.strippingInlineImageData()
            return copy
        }

        guard let data = try? Self.makeEncoder().encode(sanitized) else {
            return false
        }
        let url = fileURL
        Self.ioQueue.async {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
        return true
    }

    func deleteStore() {
        let url = fileURL
        Self.ioQueue.sync {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
