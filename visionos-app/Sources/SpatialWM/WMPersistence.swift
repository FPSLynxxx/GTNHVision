import Foundation

/// Single atomic, versioned JSON persistence store for `WMStore` (`Application Support/GTNHVision/wm_state_v2.json`).
/// Replaces scattered `UserDefaults` keys with clean schema versioning, zero base64 PNG bloat, and safe atomic writes.
final class WMPersistence {
    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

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
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    func load() -> WMPersistedStateV2? {
        guard let data = try? Data(contentsOf: fileURL),
              let state = try? decoder.decode(WMPersistedStateV2.self, from: data) else {
            return nil
        }
        return state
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

        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try encoder.encode(sanitized)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    func deleteStore() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
