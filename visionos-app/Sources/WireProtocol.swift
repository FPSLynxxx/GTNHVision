import Foundation
import simd

enum WireMsgType: UInt8 {
    case helloAtlas = 0x01
    case nearSubchunkMesh = 0x02
    case dhLodTileMesh = 0x03
    case meshUnload = 0x04
    case entityBatch = 0x05
    case telemetryTick = 0x06
    case cameraFocus = 0x07
    case inspectRequest = 0x08
    case inspectResponse = 0x09
    case clientPerf = 0x0A
    case alertBeacons = 0x0B
    case atlasTilePatch = 0x0C
}

enum RenderLayer: UInt8, CaseIterable, Hashable {
    case opaque = 0
    case cutout = 1
    case translucent = 2
    case euPower = 3
    case gtPipe = 4
    case ae2Network = 5
    case emissive = 6
    case opaqueShaded = 7
    case opaqueTorchlit = 8
    case opaqueDark = 9
}

enum TimeOfDay: String, CaseIterable, Identifiable {
    case day = "Day"
    case sunset = "Sunset"
    case night = "Night"

    var id: String { rawValue }
}

enum WeatherKind: String, CaseIterable, Identifiable, Codable {
    case clear = "Clear"
    case rain = "Rain"
    case storm = "Storm"
    case snow = "Snow"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .clear: return "sun.max.fill"
        case .rain: return "cloud.rain.fill"
        case .storm: return "cloud.bolt.rain.fill"
        case .snow: return "cloud.snow.fill"
        }
    }
}

enum XRayFilter: String, CaseIterable, Identifiable {
    case off = "All"
    case euPower = "EU Power"
    case gtPipes = "GT Pipes"
    case ae2 = "AE2"

    var id: String { rawValue }
}

/// Phase 3 Distant Horizons LOD mesh detail quality (packed into bits 4..5 of `0x07` byte 23).
enum DhQualityPreset: UInt8, CaseIterable, Identifiable {
    case fast = 0          // 32x32 T1-6 (2/4/8/16/32/64 blk) — maximum 90 fps headroom
    case ultra = 1         // 64x64 T1 (1 blk), 32x32 T2-6 (4/8/16/32/64 blk) — balanced crisp 90 fps
    case maxCapped = 2     // 64x64 T1-6 (1/2/4/8/16/32 blk) — full native DH resolution across ~8 km
    case extreme8x8 = 3    // Uncapped warning tier: 64 T1 / 128 T2-5 / 256 T6 (<=8x8 blk at 9.2 km — heavy M2 thermal/VRAM!)

    var id: UInt8 { rawValue }

    var shortLabel: String {
        switch self {
        case .fast: return "Fast"
        case .ultra: return "Ultra"
        case .maxCapped: return "Max"
        case .extreme8x8: return "8×8 ⚠"
        }
    }

    var isThermalWarningTier: Bool {
        self == .extreme8x8
    }
}

/// Phase 3 Distant Horizons multi-ring far-field range presets (packed into low nibble of `0x07` byte 23).
enum DhDistancePreset: UInt8, CaseIterable, Identifiable {
    case off = 0
    case near = 1      // Tier 1-2 (~448 m radius / 56 ch across)
    case med = 2       // Tier 1-3 (~896 m radius / 112 ch across)
    case far = 3       // Tier 1-4 (~1.8 km radius / 224 ch across)
    case ultra = 4     // Tier 1-4 Wide (~2.3 km radius / 288 ch across)
    case mega512 = 5   // Tier 1-5 (~4.6 km radius / 576 ch across -> 512x512+ chunks!)
    case horizon8k = 6 // Tier 1-6 (~9.2 km radius / 1152 ch across -> 512ch+ radius!)

    var id: UInt8 { rawValue }

    var shortLabel: String {
        switch self {
        case .off: return "Off"
        case .near: return "Near"
        case .med: return "Med"
        case .far: return "Far"
        case .ultra: return "Ultra"
        case .mega512: return "512ch"
        case .horizon8k: return "8km"
        }
    }

    var rangeDescription: String {
        switch self {
        case .off: return "Off"
        case .near: return "~450m · 56ch"
        case .med: return "~900m · 112ch"
        case .far: return "~1.8km · 224ch"
        case .ultra: return "~2.3km · 288ch"
        case .mega512: return "~4.6km · 576ch"
        case .horizon8k: return "~9.2km · 1152ch"
        }
    }

    var fogStartMeters: Float {
        switch self {
        case .off: return 240.0
        case .near: return 240.0
        case .med: return 420.0
        case .far: return 880.0
        case .ultra: return 1200.0
        case .mega512: return 2600.0
        case .horizon8k: return 5200.0
        }
    }

    var fogEndMeters: Float {
        switch self {
        case .off: return 880.0
        case .near: return 460.0
        case .med: return 880.0
        case .far: return 1720.0
        case .ultra: return 2280.0
        case .mega512: return 4480.0
        case .horizon8k: return 8960.0
        }
    }
}

struct SubchunkKey: Hashable {
    let dim: Int32
    let cx: Int32
    let cy: Int32
    let cz: Int32
    let layer: RenderLayer
}

struct HelloAtlasPacket {
    let protocolVersion: UInt32
    let width: UInt32
    let height: UInt32
    let tilePx: UInt16
    let tilesPerRow: UInt16
    let worldName: String
    let pngData: Data
}

struct AtlasTilePatch {
    let destX: Int
    let destY: Int
    let width: Int
    let height: Int
    let pngData: Data
}

struct NearSubchunkPacket {
    let key: SubchunkKey
    let positions: [SIMD3<Float>]
    let normals: [SIMD3<Float>]
    let uvs: [SIMD2<Float>]
    /// Quantized 0xRRGGBB per vertex (used only by fallback MeshDescriptor path)
    let colors: [UInt32]
    /// Full lossless 24-bit per-vertex sRGB (0xRRGGBB) for LowLevelMesh 4-corner smooth Minecraft AO!
    let rawColors: [UInt32]
    let indices: [UInt32]
}

struct DhLodKey: Hashable {
    let dim: Int32
    let tier: UInt8
    let rx: Int32
    let rz: Int32

    /// Tile footprint in Minecraft blocks: Tier 1 = 64, Tier 2 = 128, Tier 3 = 256.
    var tileBlocks: Int {
        switch tier {
        case 1: return 64
        case 2: return 128
        case 3: return 256
        default: return 64 << Int(max(0, Int(tier) - 1))
        }
    }
}

/// Tightly packed 24-byte (4-byte aligned) normal-less vertex layout for Distant Horizons LOD rings:
/// - `position` (offset 0: Float3), `color` (offset 12: linear RGBA8 -> `.uchar4Normalized`)
/// - `uv0` (offset 16: Half2 `u = blockLight (0..1)`, `v = texTileId (0..255)`, water uses neutral slot `0`)
/// - `uv1` (offset 20: Half2 tile-local block `(u, v)` repeating 1.0/block across greedy quads)
struct StockDhLodVertex {
    var px: Float
    var py: Float
    var pz: Float
    var colorRGBA: UInt32
    var u0: Float16
    var v0: Float16
    var u1: Float16
    var v1: Float16
}

struct DhLodTilePacket {
    let key: DhLodKey
    /// Pre-packed 24-byte `StockDhLodVertex` buffer decoded off-main-thread on `wireDecodeQueue` (drops dead normals & indices!).
    let vertices: [StockDhLodVertex]
    /// Number of quads (`vertices.count / 4`) for compact index-less streams.
    let quadCount: Int
    /// Optional explicit index list ONLY for deprecated legacy v1 Vertex28 streams (`nil` for all compact quad streams).
    let legacyIndices: [UInt32]?
}

struct PlayerBeaconPacket {
    let dim: Int32
    let x: Float
    let y: Float
    let z: Float
    let yawDeg: Float
    /// Optional Minecraft crosshair target block (`mc.objectMouseOver`) streamed at 10 Hz for Virtual-Monitor Companion Mode.
    let lookBlock: SIMD3<Int32>?
}

struct MeshUnloadPacket {
    let kind: UInt8
    let dim: Int32
    let x: Int32
    let yOrTier: Int32
    let z: Int32
}

struct TelemetryTick: Codable, Equatable {
    let world: String
    let mode: String
    let dim: Int32?
    let dimName: String?
    let tps: Float
    let mspt: Float
    let nearSubchunks: Int
    let dhTiles: Int
    let totalTriangles: Int?
    let originX: Int
    let originY: Int
    let originZ: Int
    // Live environment fields (optional for backward compatibility)
    let worldTime: Int64?
    let dayCount: Int?
    let moonPhase: Int?
    let rainStrength: Float?
    let thunderStrength: Float?
    let biome: String?
    let biomeTemp: Float?
    let biomeHumidity: Float?
    let canSnow: Bool?
    let skyLight: Int?
    let blockLight: Int?
    let pollution: Int?
}

/// Live structured metrics returned ONLY for blocks explicitly assigned by the user in Custom Spatial GUIs.
struct DrawerSlotMetric: Codable, Equatable {
    let slot: Int
    let itemName: String
    let itemCount: Int64
    let itemCapacity: Int64
}

struct AssignedBlockMetric: Codable, Equatable {
    let x: Int
    let y: Int
    let z: Int
    let name: String
    let status: String
    let progress: Float?
    let progressText: String?
    let euStored: String?
    let euCapacity: String?
    let euStoredNum: Double?
    let euCapacityNum: Double?
    let euPercent: Double?
    let euRate: String?
    let euRateNum: Double?
    let fluidName: String?
    let fluidStored: Int64?
    let fluidCapacity: Int64?
    let fluidPercent: Double?
    let itemName: String?
    let itemCount: Int64?
    let itemCapacity: Int64?
    let drawerSlots: [DrawerSlotMetric]?
    /// Wave 3 deep GTNH mod adapter tag (e.g. `"ae2_monitor"`, `"cropsnh"`, `"nuclear_control"`, `"thaumcraft_jar"`, `"botania_mana"`).
    var modKind: String? = nil
    /// Wave 3 rich adapter detail label (e.g. `"G:21 Ga:31 Re:0"`, `"Ordo · 48/64"`, `"Emit >= 10k"`).
    var extraLabel: String? = nil
    /// Wave 3 generic numeric stored value (Mana, Essentia, Crop growth %, AE2 item count, Reactor heat).
    var customStoredNum: Double? = nil
    /// Wave 3 generic numeric capacity/threshold value corresponding to `customStoredNum`.
    var customCapacityNum: Double? = nil

    var coordKey: String { "\(x),\(y),\(z)" }
}

struct WidgetPollBatch: Codable {
    let widgetPoll: Bool?
    let blocks: [AssignedBlockMetric]
}

struct AlertBeacon: Codable, Equatable, Identifiable {
    let x: Int
    let y: Int
    let z: Int
    let severity: String
    let kind: String
    let label: String
    let detail: String

    var id: String { "\(x),\(y),\(z),\(kind)" }
}

struct AlertBeaconBatch: Codable {
    let alerts: [AlertBeacon]
}

struct InspectRequestPayload: Codable {
    let dim: Int32
    let fx: Float
    let fy: Float
    let fz: Float
}

struct InspectResult: Codable, Equatable {
    let x: Int
    let y: Int
    let z: Int
    let meta: Int
    let name: String
    let mod: String
    let category: String
    let status: String
    let statusColor: String
    let progress: Float
    let progressText: String
    let euText: String
    let lines: [String]
    let items: [String]
    /// Base64 PNG of the actual WAILA tooltip as captured in-game; nil means unavailable or still loading.
    let wailaImage: String?
    /// Native pixel dimensions of `wailaImage`.
    let wailaImageWidth: Int?
    let wailaImageHeight: Int?
    /// Reason the tooltip capture failed, when it actually failed.
    let wailaError: String?
    /// Optional correlation ID for persisted locked-element validation (`nil` for primary WAILA stream).
    let validateId: String?
    /// Optional validation result (`true` = block still exists/matches, `false` = removed/changed/unloaded).
    let isValid: Bool?
    /// True when emitted by Phase 4 Pure Server-Side Mode (`wailaImage == nil`, rendered natively as Liquid Glass vector UI on AVP).
    var headlessNative: Bool? = nil

    /// Returns a lightweight copy without base64 `wailaImage` bytes so session persistence stays tiny.
    func strippingWailaImage() -> InspectResult {
        InspectResult(
            x: x, y: y, z: z, meta: meta,
            name: name, mod: mod, category: category,
            status: status, statusColor: statusColor,
            progress: progress, progressText: progressText,
            euText: euText, lines: lines, items: items,
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: wailaError, validateId: validateId, isValid: isValid,
            headlessNative: headlessNative
        )
    }
}

enum WireDecoder {
    static let maxVerticesPerSubchunk = 262_144
    static let maxIndicesPerSubchunk = 786_432
    static let maxAtlasPatchesPerFrame = 4_096
    static let dhCompactQuadFlag: UInt32 = 0x8000_0000
    static let dhAtlasTierMarker: UInt8 = 0xFF
    /// High bit on wire `msgType` indicating `[u32LE uncompressedLen][raw LZ4 block...]` framing.
    static let lz4CompressedFlag: UInt8 = 0x80
    /// `0x07 CAMERA_FOCUS` `mode` bit advertising Vision Pro Raw LZ4 frame decompression support.
    static let cameraFocusSupportsLz4Flag: UInt8 = 0x04
    static let maxLz4UncompressedBytes = 64 * 1024 * 1024

    /// Exact IEC 61966-2-1 sRGB -> linear byte LUT for DH vertex colors so Tier 1 matches Tier 0 `.rgba8Unorm_srgb` hardware decode 1:1!
    static let dhSrgbToLinearByte: [UInt8] = (0..<256).map { i in
        let s = Double(i) / 255.0
        let lin = (s <= 0.04045) ? (s / 12.92) : pow((s + 0.055) / 1.055, 2.4)
        return UInt8(min(255, max(0, Int((lin * 255.0).rounded()))))
    }

    static func decodeHeader(_ data: Data) -> (UInt8, Data)? {
        guard data.count >= 5 else { return nil }
        let s = data.startIndex
        let rawType = data[s]
        let outerPayloadLen = Int(data.readUInt32LE(at: 1))
        guard outerPayloadLen >= 0, data.count >= 5 + outerPayloadLen else { return nil }
        if (rawType & lz4CompressedFlag) != 0 {
            guard outerPayloadLen >= 4 else { return nil }
            let uncompressedLenRaw = data.readUInt32LE(at: 5)
            guard uncompressedLenRaw <= UInt32(maxLz4UncompressedBytes) else { return nil }
            let uncompressedCount = Int(uncompressedLenRaw)
            let compressedSlice = data.subdata(in: (s + 9)..<(s + 5 + outerPayloadLen))
            guard let decompressed = decompressLz4RawBlock(compressedSlice, uncompressedCount: uncompressedCount) else {
                return nil
            }
            return (rawType & 0x7F, decompressed)
        }
        return (rawType, data.subdata(in: (s + 5)..<(s + 5 + outerPayloadLen)))
    }

    /// Bounds-checked pure-Swift Yann Collet Standard Raw LZ4 Block decompressor.
    /// Decodes `[token][extLitLen...][literals][u16LE backOffset][extMatchLen...]` sequences,
    /// supporting overlapping RLE matches (`backOffset < matchLen`) and rejecting any malformed or truncated input.
    static func decompressLz4RawBlock(_ src: Data, uncompressedCount: Int) -> Data? {
        guard uncompressedCount >= 0, uncompressedCount <= maxLz4UncompressedBytes else { return nil }
        if uncompressedCount == 0 {
            return src.isEmpty ? Data() : nil
        }
        guard !src.isEmpty else { return nil }

        var out = Data(count: uncompressedCount)
        let ok = out.withUnsafeMutableBytes { dstRaw -> Bool in
            src.withUnsafeBytes { srcRaw -> Bool in
                guard let dBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let sBase = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return false
                }
                let sEnd = srcRaw.count
                let dEnd = uncompressedCount
                var sIdx = 0
                var dIdx = 0

                while sIdx < sEnd {
                    let token = Int(sBase[sIdx])
                    sIdx += 1

                    var litLen = (token >> 4) & 0x0F
                    if litLen == 15 {
                        while true {
                            guard sIdx < sEnd else { return false }
                            let ext = Int(sBase[sIdx])
                            sIdx += 1
                            guard litLen <= dEnd - ext else { return false }
                            litLen += ext
                            if ext != 255 { break }
                        }
                    }

                    guard litLen >= 0, sIdx + litLen <= sEnd, dIdx + litLen <= dEnd else {
                        return false
                    }
                    if litLen > 0 {
                        dBase.advanced(by: dIdx).update(from: sBase.advanced(by: sIdx), count: litLen)
                        sIdx += litLen
                        dIdx += litLen
                    }

                    // Standard raw LZ4 block: the final sequence terminates immediately after its literals (match nibble == 0).
                    if sIdx == sEnd {
                        guard (token & 0x0F) == 0 else { return false }
                        break
                    }

                    guard sIdx + 2 <= sEnd else { return false }
                    let backOffset = Int(sBase[sIdx]) | (Int(sBase[sIdx + 1]) << 8)
                    sIdx += 2
                    guard backOffset > 0, backOffset <= dIdx else { return false }

                    var matchLen = (token & 0x0F) + 4
                    if (token & 0x0F) == 15 {
                        while true {
                            guard sIdx < sEnd else { return false }
                            let ext = Int(sBase[sIdx])
                            sIdx += 1
                            guard matchLen <= dEnd - ext else { return false }
                            matchLen += ext
                            if ext != 255 { break }
                        }
                    }

                    guard dIdx + matchLen <= dEnd else { return false }
                    var matchSrc = dIdx - backOffset
                    if backOffset >= matchLen {
                        dBase.advanced(by: dIdx).update(from: dBase.advanced(by: matchSrc), count: matchLen)
                        dIdx += matchLen
                    } else {
                        // Overlapping RLE / periodic match (backOffset < matchLen): forward byte-by-byte copy.
                        for _ in 0..<matchLen {
                            dBase[dIdx] = dBase[matchSrc]
                            dIdx += 1
                            matchSrc += 1
                        }
                    }
                }

                return sIdx == sEnd && dIdx == dEnd
            }
        }
        return ok ? out : nil
    }

    /// Pure-Swift Standard Raw LZ4 Block compressor matching Java/Rust/JS raw LZ4 block framing bit-for-bit.
    static func compressLz4RawBlock(_ src: Data) -> Data {
        if src.isEmpty { return Data() }

        func appendExtLength(_ out: inout Data, _ remaining: Int) {
            var rem = remaining
            while rem >= 255 {
                out.append(255)
                rem -= 255
            }
            out.append(UInt8(rem))
        }

        return src.withUnsafeBytes { srcRaw -> Data in
            let n = srcRaw.count
            guard n > 0, let sBase = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return Data()
            }
            var out = Data()
            out.reserveCapacity(n + (n / 255) + 16)

            if n < 13 {
                let litNib = min(n, 15)
                out.append(UInt8(litNib << 4))
                if n >= 15 {
                    appendExtLength(&out, n - 15)
                }
                out.append(sBase, count: n)
                return out
            }

            @inline(__always)
            func readU32(_ pos: Int) -> UInt32 {
                UInt32(sBase[pos])
                    | (UInt32(sBase[pos + 1]) << 8)
                    | (UInt32(sBase[pos + 2]) << 16)
                    | (UInt32(sBase[pos + 3]) << 24)
            }

            var hashTable = [Int32](repeating: -1, count: 4096)
            let mfLimit = n - 12
            let matchLimit = n - 5
            var anchor = 0
            var ip = 0

            while ip <= mfLimit {
                let seq = readU32(ip)
                let h = Int((seq &* 2654435761) >> 20) & 0x0FFF
                let ref = Int(hashTable[h])
                hashTable[h] = Int32(ip)
                let offset = ip - ref

                if ref >= 0, offset > 0, offset <= 65_535, readU32(ref) == seq {
                    var matchLen = 4
                    while ip + matchLen < matchLimit && sBase[ref + matchLen] == sBase[ip + matchLen] {
                        matchLen += 1
                    }

                    let litLen = ip - anchor
                    let litNib = min(litLen, 15)
                    let matchExtra = matchLen - 4
                    let matchNib = min(matchExtra, 15)
                    out.append(UInt8((litNib << 4) | matchNib))
                    if litLen >= 15 {
                        appendExtLength(&out, litLen - 15)
                    }
                    if litLen > 0 {
                        out.append(sBase.advanced(by: anchor), count: litLen)
                    }
                    out.append(UInt8(offset & 0xFF))
                    out.append(UInt8((offset >> 8) & 0xFF))
                    if matchExtra >= 15 {
                        appendExtLength(&out, matchExtra - 15)
                    }

                    ip += matchLen
                    anchor = ip
                } else {
                    ip += 1
                }
            }

            let tailLen = n - anchor
            let tailNib = min(tailLen, 15)
            out.append(UInt8(tailNib << 4))
            if tailLen >= 15 {
                appendExtLength(&out, tailLen - 15)
            }
            if tailLen > 0 {
                out.append(sBase.advanced(by: anchor), count: tailLen)
            }
            return out
        }
    }

    /// Wraps an arbitrary payload into a `0x80 | msgType` LZ4-compressed binary wire frame (`[u8 type|0x80][u32LE outerLen][u32LE rawLen][lz4...]`).
    static func encodeLz4Frame(msgType: UInt8, payload: Data) -> Data {
        let compressed = compressLz4RawBlock(payload)
        let outerLen = UInt32(4 + compressed.count)
        var frame = Data(capacity: 9 + compressed.count)
        frame.append(msgType | lz4CompressedFlag)
        frame.appendLE(outerLen)
        frame.appendLE(UInt32(payload.count))
        frame.append(compressed)
        return frame
    }

    static func decodeHelloAtlas(_ payload: Data) -> HelloAtlasPacket? {
        guard payload.count >= 24 else { return nil }
        let s = payload.startIndex
        var offset = 0
        let version = payload.readUInt32LE(at: offset); offset += 4
        let width = payload.readUInt32LE(at: offset); offset += 4
        let height = payload.readUInt32LE(at: offset); offset += 4
        let tilePx = payload.readUInt16LE(at: offset); offset += 2
        let tilesPerRow = payload.readUInt16LE(at: offset); offset += 2
        let nameLen = Int(payload.readUInt32LE(at: offset)); offset += 4
        guard nameLen >= 0, nameLen <= 4096, offset + nameLen + 4 <= payload.count else { return nil }
        let nameData = payload.subdata(in: (s + offset)..<(s + offset + nameLen)); offset += nameLen
        let worldName = String(data: nameData, encoding: .utf8) ?? "GTNH"
        let pngLen = Int(payload.readUInt32LE(at: offset)); offset += 4
        guard pngLen >= 0, offset + pngLen <= payload.count else { return nil }
        let pngData = payload.subdata(in: (s + offset)..<(s + offset + pngLen))
        return HelloAtlasPacket(
            protocolVersion: version,
            width: width,
            height: height,
            tilePx: tilePx,
            tilesPerRow: tilesPerRow,
            worldName: worldName,
            pngData: pngData
        )
    }

    static func decodeNearSubchunk(_ payload: Data) -> NearSubchunkPacket? {
        guard payload.count >= 25 else { return nil }
        return payload.withUnsafeBytes { raw -> NearSubchunkPacket? in
            let dim = Int32(bitPattern: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian)
            let cx = Int32(bitPattern: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian)
            let cy = Int32(bitPattern: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian)
            let cz = Int32(bitPattern: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian)
            guard let layer = RenderLayer(rawValue: raw.load(fromByteOffset: 16, as: UInt8.self)) else { return nil }
            let vCountRaw = raw.loadUnaligned(fromByteOffset: 17, as: UInt32.self).littleEndian
            let iCountRaw = raw.loadUnaligned(fromByteOffset: 21, as: UInt32.self).littleEndian
            guard vCountRaw <= UInt32(maxVerticesPerSubchunk),
                  iCountRaw <= UInt32(maxIndicesPerSubchunk),
                  iCountRaw % 3 == 0 else {
                return nil
            }
            let vCount = Int(vCountRaw)
            let iCount = Int(iCountRaw)

            let expectedV2 = 25 + vCount * 36 + iCount * 4
            let expectedV1 = 25 + vCount * 32 + iCount * 4
            let isV2: Bool
            if payload.count == expectedV2 {
                isV2 = true
            } else if payload.count == expectedV1 {
                isV2 = false
            } else {
                return nil
            }
            let stride = isV2 ? 36 : 32

            var positions: [SIMD3<Float>] = []
            var normals: [SIMD3<Float>] = []
            var uvs: [SIMD2<Float>] = []
            var colors: [UInt32] = []
            var rawColors: [UInt32] = []
            positions.reserveCapacity(vCount)
            normals.reserveCapacity(vCount)
            uvs.reserveCapacity(vCount)
            colors.reserveCapacity(vCount)
            rawColors.reserveCapacity(vCount)

            var off = 25
            for _ in 0..<vCount {
                let px = Float(bitPattern: raw.loadUnaligned(fromByteOffset: off, as: UInt32.self).littleEndian)
                let py = Float(bitPattern: raw.loadUnaligned(fromByteOffset: off + 4, as: UInt32.self).littleEndian)
                let pz = Float(bitPattern: raw.loadUnaligned(fromByteOffset: off + 8, as: UInt32.self).littleEndian)
                let nx = Float(bitPattern: raw.loadUnaligned(fromByteOffset: off + 12, as: UInt32.self).littleEndian)
                let ny = Float(bitPattern: raw.loadUnaligned(fromByteOffset: off + 16, as: UInt32.self).littleEndian)
                let nz = Float(bitPattern: raw.loadUnaligned(fromByteOffset: off + 20, as: UInt32.self).littleEndian)
                let u = Float(bitPattern: raw.loadUnaligned(fromByteOffset: off + 24, as: UInt32.self).littleEndian)
                let v = Float(bitPattern: raw.loadUnaligned(fromByteOffset: off + 28, as: UInt32.self).littleEndian)
                guard px.isFinite, py.isFinite, pz.isFinite,
                      nx.isFinite, ny.isFinite, nz.isFinite,
                      u.isFinite, v.isFinite else {
                    return nil
                }
                positions.append(SIMD3<Float>(px, py, pz))
                normals.append(SIMD3<Float>(nx, ny, nz))
                uvs.append(SIMD2<Float>(u, v))
                if isV2 {
                    let r = UInt32(raw.load(fromByteOffset: off + 32, as: UInt8.self))
                    let g = UInt32(raw.load(fromByteOffset: off + 33, as: UInt8.self))
                    let b = UInt32(raw.load(fromByteOffset: off + 34, as: UInt8.self))
                    rawColors.append((r << 16) | (g << 8) | b)
                    if r >= 242 && g >= 242 && b >= 242 {
                        colors.append(0xFFFFFF)
                    } else {
                        let maxC = max(r, max(g, b))
                        let minC = min(r, min(g, b))
                        if maxC - minC <= 12 {
                            let avg = (r + g + b) / 3
                            let step = min(7, (avg + 18) / 36)
                            let q = min(255, step * 36 + (step == 7 ? 3 : 0))
                            colors.append((q << 16) | (q << 8) | q)
                        } else {
                            let qr = min(255, ((r + 16) / 32) * 32)
                            let qg = min(255, ((g + 16) / 32) * 32)
                            let qb = min(255, ((b + 16) / 32) * 32)
                            colors.append((qr << 16) | (qg << 8) | qb)
                        }
                    }
                } else {
                    rawColors.append(0xFFFFFF)
                    colors.append(0xFFFFFF)
                }
                off += stride
            }

            var indices: [UInt32] = []
            indices.reserveCapacity(iCount)
            for _ in 0..<iCount {
                let idx = raw.loadUnaligned(fromByteOffset: off, as: UInt32.self).littleEndian
                guard idx < vCountRaw else { return nil }
                indices.append(idx)
                off += 4
            }

            let key = SubchunkKey(dim: dim, cx: cx, cy: cy, cz: cz, layer: layer)
            return NearSubchunkPacket(
                key: key,
                positions: positions,
                normals: normals,
                uvs: uvs,
                colors: colors,
                rawColors: rawColors,
                indices: indices
            )
        }
    }

    static func decodeDhBlockAtlas(_ payload: Data) -> Data? {
        guard payload.count >= 21 else { return nil }
        let s = payload.startIndex
        guard payload[s + 4] == dhAtlasTierMarker else { return nil }
        let pngLen = Int(payload.readUInt32LE(at: 13))
        guard pngLen > 0, pngLen <= 4 * 1024 * 1024, 21 + pngLen <= payload.count else { return nil }
        return payload.subdata(in: (s + 21)..<(s + 21 + pngLen))
    }

    static func decodeDhLodTileMesh(_ payload: Data) -> DhLodTilePacket? {
        guard payload.count >= 21 else { return nil }
        return payload.withUnsafeBytes { raw -> DhLodTilePacket? in
            let dim = Int32(bitPattern: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian)
            let tier = raw.load(fromByteOffset: 4, as: UInt8.self)
            guard tier >= 1 && tier <= 6 else { return nil }
            let rx = Int32(bitPattern: raw.loadUnaligned(fromByteOffset: 5, as: UInt32.self).littleEndian)
            let rz = Int32(bitPattern: raw.loadUnaligned(fromByteOffset: 9, as: UInt32.self).littleEndian)
            let vCountRaw = raw.loadUnaligned(fromByteOffset: 13, as: UInt32.self).littleEndian
            let iCountRaw = raw.loadUnaligned(fromByteOffset: 17, as: UInt32.self).littleEndian

            // Rank #3: 12-byte/vertex index-less Compact Quad Stream (`indexCount` high bit set!)
            // Pre-packs directly into 24-byte `StockDhLodVertex` on `wireDecodeQueue` (zero normals, zero indices, IEC 2.2 linear RGB!).
            if (iCountRaw & dhCompactQuadFlag) != 0 {
                let quadCount = Int(iCountRaw & 0x7FFF_FFFF)
                let vCount = Int(vCountRaw)
                let iCount = quadCount * 6
                guard vCount == quadCount * 4,
                      vCount <= maxVerticesPerSubchunk,
                      iCount <= maxIndicesPerSubchunk,
                      payload.count >= 21 + vCount * 12 else {
                    return nil
                }

                var vertices: [StockDhLodVertex] = []
                vertices.reserveCapacity(vCount)

                // Exact vanilla Minecraft directional face shading (UP=1.0, DOWN=0.5, NS=0.8, EW=0.6)
                let dirShades: [Float] = [1.0, 0.5, 0.8, 0.8, 0.6, 0.6]
                let lut = dhSrgbToLinearByte

                var off = 21
                for _ in 0..<vCount {
                    let ix = Int16(bitPattern: raw.loadUnaligned(fromByteOffset: off, as: UInt16.self).littleEndian)
                    let iy = Int16(bitPattern: raw.loadUnaligned(fromByteOffset: off + 2, as: UInt16.self).littleEndian)
                    let iz = Int16(bitPattern: raw.loadUnaligned(fromByteOffset: off + 4, as: UInt16.self).littleEndian)
                    let rByte = Float(raw.load(fromByteOffset: off + 6, as: UInt8.self))
                    let gByte = Float(raw.load(fromByteOffset: off + 7, as: UInt8.self))
                    let bByte = Float(raw.load(fromByteOffset: off + 8, as: UInt8.self))
                    let texTileId = raw.load(fromByteOffset: off + 9, as: UInt8.self)
                    let packedLight = raw.load(fromByteOffset: off + 10, as: UInt8.self)
                    let flags = raw.load(fromByteOffset: off + 11, as: UInt8.self)
                    off += 12

                    let normalIdx = min(5, Int(flags & 0x07))
                    let microX = (flags >> 3) & 0x03
                    let microZ = (flags >> 5) & 0x03
                    let isWater = (flags & 0x80) != 0

                    let ox: Float = microX == 1 ? 0.01 : (microX == 2 ? -0.01 : 0.0)
                    let oz: Float = microZ == 1 ? 0.01 : (microZ == 2 ? -0.01 : 0.0)
                    let fx = Float(ix) + ox
                    // Watertight -0.0711m water offset (+ -0.04m DH ring bias = -1/9m exact match to MC BlockLiquid 8/9!)
                    // Sealed by Java coastal bank skirts (effectiveNeighborGroundY returns topY-1 next to water).
                    let fy = isWater ? (Float(iy) - 0.0711) : Float(iy)
                    let fz = Float(iz) + oz

                    // Exact Tier 0 <-> Tier 1 gamma & light-curve parity:
                    // Linearize raw albedo via IEC 2.4 (`lut`), then multiply by `pow(shade, 1.45)` matching Tier 0's `srgbToLinearByte`
                    // and `applySmoothLight` quadratic curve (`0.54 + 0.46*(t*(0.7+0.3*t))`) so grass, cliffs & shade match seamlessly!
                    let skyNorm = Float(packedLight >> 4) / 15.0
                    let blkNorm = Float(packedLight & 0x0F) / 15.0
                    let skyBright = 0.54 + 0.46 * (skyNorm * (0.7 + 0.3 * skyNorm))
                    let shade = min(1.0, max(0.0, dirShades[normalIdx] * max(skyBright, blkNorm)))
                    let shadeLin = pow(shade, 1.45)
                    let rLin = UInt32(min(255, max(0, Int((Float(lut[Int(rByte)]) * shadeLin).rounded()))))
                    let gLin = UInt32(min(255, max(0, Int((Float(lut[Int(gByte)]) * shadeLin).rounded()))))
                    let bLin = UInt32(min(255, max(0, Int((Float(lut[Int(bByte)]) * shadeLin).rounded()))))
                    let packedColor = rLin | (gLin << 8) | (bLin << 16) | 0xFF00_0000

                    let u1Val: Float16
                    let v1Val: Float16
                    switch normalIdx {
                    case 0, 1:
                        u1Val = Float16(ix)
                        v1Val = Float16(iz)
                    case 2, 3:
                        u1Val = Float16(ix)
                        v1Val = Float16(-Int(iy))
                    default:
                        u1Val = Float16(iz)
                        v1Val = Float16(-Int(iy))
                    }

                    vertices.append(StockDhLodVertex(
                        px: fx, py: fy, pz: fz,
                        colorRGBA: packedColor,
                        u0: Float16(blkNorm),
                        v0: isWater ? Float16(0.0) : Float16(texTileId),
                        u1: u1Val,
                        v1: v1Val
                    ))
                }

                return DhLodTilePacket(
                    key: DhLodKey(dim: dim, tier: tier, rx: rx, rz: rz),
                    vertices: vertices,
                    quadCount: quadCount,
                    legacyIndices: nil
                )
            }

            // Legacy v1 Vertex28 + explicit index stream fallback
            guard vCountRaw <= UInt32(maxVerticesPerSubchunk),
                  iCountRaw <= UInt32(maxIndicesPerSubchunk),
                  iCountRaw % 3 == 0 else {
                return nil
            }
            let vCount = Int(vCountRaw)
            let iCount = Int(iCountRaw)
            let expectedBytes = 21 + vCount * 28 + iCount * 4
            guard payload.count >= expectedBytes else { return nil }

            var vertices: [StockDhLodVertex] = []
            vertices.reserveCapacity(vCount)
            let lut = dhSrgbToLinearByte

            var offset = 21
            for _ in 0..<vCount {
                let px = Float(bitPattern: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian)
                let py = Float(bitPattern: raw.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self).littleEndian)
                let pz = Float(bitPattern: raw.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self).littleEndian)
                let rgba = raw.loadUnaligned(fromByteOffset: offset + 24, as: UInt32.self).littleEndian
                guard px.isFinite && py.isFinite && pz.isFinite else { return nil }
                let rLin = UInt32(lut[Int(rgba & 0xFF)])
                let gLin = UInt32(lut[Int((rgba >> 8) & 0xFF)])
                let bLin = UInt32(lut[Int((rgba >> 16) & 0xFF)])
                let aByte = (rgba >> 24) & 0xFF
                let packedColor = rLin | (gLin << 8) | (bLin << 16) | (aByte << 24)
                vertices.append(StockDhLodVertex(
                    px: px, py: py, pz: pz,
                    colorRGBA: packedColor,
                    u0: 0, v0: 0, u1: 0, v1: 0
                ))
                offset += 28
            }

            var indices: [UInt32] = []
            indices.reserveCapacity(iCount)
            for _ in 0..<iCount {
                let idx = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian
                guard Int(idx) < vCount else { return nil }
                indices.append(idx)
                offset += 4
            }

            return DhLodTilePacket(
                key: DhLodKey(dim: dim, tier: tier, rx: rx, rz: rz),
                vertices: vertices,
                quadCount: iCount / 6,
                legacyIndices: indices
            )
        }
    }

    static func decodeAtlasTilePatches(_ payload: Data) -> [AtlasTilePatch] {
        guard payload.count >= 2 else { return [] }
        let s = payload.startIndex
        let count = min(Int(payload.readUInt16LE(at: 0)), maxAtlasPatchesPerFrame)
        var offset = 2
        var patches: [AtlasTilePatch] = []
        patches.reserveCapacity(min(count, 256))
        for _ in 0..<count {
            guard offset + 12 <= payload.count else { break }
            let dx = Int(payload.readUInt16LE(at: offset)); offset += 2
            let dy = Int(payload.readUInt16LE(at: offset)); offset += 2
            let w = Int(payload.readUInt16LE(at: offset)); offset += 2
            let h = Int(payload.readUInt16LE(at: offset)); offset += 2
            let pngLen = Int(payload.readUInt32LE(at: offset)); offset += 4
            guard pngLen > 0, offset + pngLen <= payload.count else { break }
            let png = payload.subdata(in: (s + offset)..<(s + offset + pngLen))
            offset += pngLen
            patches.append(AtlasTilePatch(destX: dx, destY: dy, width: w, height: h, pngData: png))
        }
        return patches
    }

    static func decodeMeshUnload(_ payload: Data) -> MeshUnloadPacket? {
        guard payload.count >= 17 else { return nil }
        return MeshUnloadPacket(
            kind: payload[payload.startIndex],
            dim: payload.readInt32LE(at: 1),
            x: payload.readInt32LE(at: 5),
            yOrTier: payload.readInt32LE(at: 9),
            z: payload.readInt32LE(at: 13)
        )
    }

    static func decodePlayerBeacon(_ payload: Data) -> PlayerBeaconPacket? {
        guard payload.count >= 20 else { return nil }
        let x = payload.readFloat32LE(at: 4)
        let y = payload.readFloat32LE(at: 8)
        let z = payload.readFloat32LE(at: 12)
        let yawDeg = payload.readFloat32LE(at: 16)
        guard x.isFinite, y.isFinite, z.isFinite, yawDeg.isFinite else { return nil }
        var lookBlock: SIMD3<Int32>? = nil
        if payload.count >= 33 {
            let hasLook = payload[payload.startIndex + 20] != 0
            if hasLook {
                lookBlock = SIMD3<Int32>(
                    payload.readInt32LE(at: 21),
                    payload.readInt32LE(at: 25),
                    payload.readInt32LE(at: 29)
                )
            }
        }
        return PlayerBeaconPacket(
            dim: payload.readInt32LE(at: 0),
            x: x,
            y: y,
            z: z,
            yawDeg: yawDeg,
            lookBlock: lookBlock
        )
    }

    static func encodeCameraFocus(
        dim: Int32,
        x: Float,
        y: Float,
        z: Float,
        immersive: Bool,
        nearRadius: UInt8,
        dhFlags: UInt8,
        useBaseAnchor: Bool = false,
        advertiseLz4: Bool = true
    ) -> Data {
        var payload = Data(capacity: 19)
        payload.appendLE(dim)
        payload.appendLE(x)
        payload.appendLE(y)
        payload.appendLE(z)
        let modeByte: UInt8 = (immersive ? 0x01 : 0x00)
            | (useBaseAnchor ? 0x02 : 0x00)
            | (advertiseLz4 ? cameraFocusSupportsLz4Flag : 0x00)
        payload.append(modeByte)
        payload.append(nearRadius)
        payload.append(dhFlags)

        var frame = Data(capacity: 5 + payload.count)
        frame.append(WireMsgType.cameraFocus.rawValue)
        frame.appendLE(UInt32(payload.count))
        frame.append(payload)
        return frame
    }

    static func encodeClientPerf(_ snapshot: ClientPerfSnapshot) -> Data? {
        guard let json = try? JSONEncoder().encode(snapshot) else { return nil }
        var frame = Data(capacity: 5 + json.count)
        frame.append(WireMsgType.clientPerf.rawValue)
        frame.appendLE(UInt32(json.count))
        frame.append(json)
        return frame
    }

    static func encodeInspectRequest(dim: Int32, fx: Float, fy: Float, fz: Float) -> Data? {
        let req = InspectRequestPayload(dim: dim, fx: fx, fy: fy, fz: fz)
        guard let json = try? JSONEncoder().encode(req) else { return nil }
        var frame = Data(capacity: 5 + json.count)
        frame.append(WireMsgType.inspectRequest.rawValue)
        frame.appendLE(UInt32(json.count))
        frame.append(json)
        return frame
    }

    /// Stops the active WAILA tooltip stream (`{"cancel":true}` on the inspect request type).
    static func encodeInspectCancel() -> Data {
        let json = Data(#"{"cancel":true}"#.utf8)
        var frame = Data(capacity: 5 + json.count)
        frame.append(WireMsgType.inspectRequest.rawValue)
        frame.appendLE(UInt32(json.count))
        frame.append(json)
        return frame
    }

    static func encodeValidateRequest(
        validateId: String,
        x: Int,
        y: Int,
        z: Int,
        expectedName: String,
        liveRefresh: Bool = false,
        dim: Int32? = nil
    ) -> Data? {
        struct ValidatePayload: Codable {
            let validateId: String
            let x: Int
            let y: Int
            let z: Int
            let expectedName: String
            let liveRefresh: Bool?
            let dim: Int32?
        }
        guard let json = try? JSONEncoder().encode(
            ValidatePayload(
                validateId: validateId,
                x: x,
                y: y,
                z: z,
                expectedName: expectedName,
                liveRefresh: liveRefresh ? true : nil,
                dim: dim
            )
        ) else { return nil }
        var frame = Data(capacity: 5 + json.count)
        frame.append(WireMsgType.inspectRequest.rawValue)
        frame.appendLE(UInt32(json.count))
        frame.append(json)
        return frame
    }
}

private extension Data {
    func readUInt16LE(at offset: Int) -> UInt16 {
        let i = startIndex + offset
        return UInt16(self[i]) | (UInt16(self[i + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i])
            | (UInt32(self[i + 1]) << 8)
            | (UInt32(self[i + 2]) << 16)
            | (UInt32(self[i + 3]) << 24)
    }

    func readInt32LE(at offset: Int) -> Int32 {
        Int32(bitPattern: readUInt32LE(at: offset))
    }

    func readFloat32LE(at offset: Int) -> Float {
        Float(bitPattern: readUInt32LE(at: offset))
    }

    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Int32) {
        appendLE(UInt32(bitPattern: value))
    }

    mutating func appendLE(_ value: Float) {
        appendLE(value.bitPattern)
    }
}
