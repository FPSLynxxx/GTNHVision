import XCTest
import simd
@testable import GTNHVision

final class WireProtocolAndBridgeTests: XCTestCase {

    // MARK: - Little-Endian Binary Test Builders

    private func appendU16(_ d: inout Data, _ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    private func appendI16(_ d: inout Data, _ v: Int16) {
        appendU16(&d, UInt16(bitPattern: v))
    }

    private func appendU32(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    private func appendI32(_ d: inout Data, _ v: Int32) {
        appendU32(&d, UInt32(bitPattern: v))
    }

    private func appendF32(_ d: inout Data, _ v: Float) {
        appendU32(&d, v.bitPattern)
    }

    private func wrapFrame(_ msgType: UInt8, payload: Data) -> Data {
        var frame = Data(capacity: 5 + payload.count)
        frame.append(msgType)
        appendU32(&frame, UInt32(payload.count))
        frame.append(payload)
        return frame
    }

    // MARK: - 1. Opcodes, RenderLayers & Presets

    func testAllWireOpcodesAndRenderLayersMatchSpec() {
        XCTAssertEqual(WireMsgType.helloAtlas.rawValue, 0x01)
        XCTAssertEqual(WireMsgType.nearSubchunkMesh.rawValue, 0x02)
        XCTAssertEqual(WireMsgType.dhLodTileMesh.rawValue, 0x03)
        XCTAssertEqual(WireMsgType.meshUnload.rawValue, 0x04)
        XCTAssertEqual(WireMsgType.entityBatch.rawValue, 0x05)
        XCTAssertEqual(WireMsgType.telemetryTick.rawValue, 0x06)
        XCTAssertEqual(WireMsgType.cameraFocus.rawValue, 0x07)
        XCTAssertEqual(WireMsgType.inspectRequest.rawValue, 0x08)
        XCTAssertEqual(WireMsgType.inspectResponse.rawValue, 0x09)
        XCTAssertEqual(WireMsgType.clientPerf.rawValue, 0x0A)
        XCTAssertEqual(WireMsgType.alertBeacons.rawValue, 0x0B)
        XCTAssertEqual(WireMsgType.atlasTilePatch.rawValue, 0x0C)

        XCTAssertEqual(RenderLayer.allCases.count, 10)
        for (idx, layer) in RenderLayer.allCases.enumerated() {
            XCTAssertEqual(Int(layer.rawValue), idx)
        }
    }

    func testDhQualityAndDistancePresetsMetadataAndFogMonotonicity() {
        XCTAssertEqual(DhQualityPreset.allCases.map(\.rawValue), [0, 1, 2, 3])
        XCTAssertFalse(DhQualityPreset.fast.isThermalWarningTier)
        XCTAssertFalse(DhQualityPreset.ultra.isThermalWarningTier)
        XCTAssertFalse(DhQualityPreset.maxCapped.isThermalWarningTier)
        XCTAssertTrue(DhQualityPreset.extreme8x8.isThermalWarningTier)
        for q in DhQualityPreset.allCases {
            XCTAssertFalse(q.shortLabel.isEmpty)
        }

        XCTAssertEqual(DhDistancePreset.allCases.map(\.rawValue), [0, 1, 2, 3, 4, 5, 6])
        var prevEnd: Float = 0
        for d in DhDistancePreset.allCases where d != .off {
            XCTAssertFalse(d.shortLabel.isEmpty)
            XCTAssertFalse(d.rangeDescription.isEmpty)
            XCTAssertLessThan(d.fogStartMeters, d.fogEndMeters)
            XCTAssertGreaterThan(d.fogEndMeters, prevEnd)
            prevEnd = d.fogEndMeters
        }
    }

    // MARK: - 2. Header Framing & Non-Zero Slices

    func testDecodeHeaderEdgeCases() {
        XCTAssertNil(WireDecoder.decodeHeader(Data()))
        XCTAssertNil(WireDecoder.decodeHeader(Data([0x01, 0, 0, 0]))) // < 5 bytes

        // Declared length exceeds actual buffer
        var truncated = Data([WireMsgType.telemetryTick.rawValue])
        appendU32(&truncated, 10)
        truncated.append(contentsOf: [1, 2, 3])
        XCTAssertNil(WireDecoder.decodeHeader(truncated))

        // Zero-length payload is valid
        let emptyPayloadFrame = wrapFrame(WireMsgType.alertBeacons.rawValue, payload: Data())
        guard let (op, body) = WireDecoder.decodeHeader(emptyPayloadFrame) else {
            return XCTFail("Expected zero-length payload frame to decode")
        }
        XCTAssertEqual(op, WireMsgType.alertBeacons.rawValue)
        XCTAssertTrue(body.isEmpty)

        // Trailing garbage ignored; non-zero Data slice decodes cleanly
        var padded = Data([0xDE, 0xAD])
        padded.append(wrapFrame(WireMsgType.telemetryTick.rawValue, payload: Data("ok".utf8)))
        padded.append(contentsOf: [0xFF, 0xFE])
        let slice = padded[2...]
        guard let (sOp, sBody) = WireDecoder.decodeHeader(slice) else {
            return XCTFail("Expected non-zero slice to decode")
        }
        XCTAssertEqual(sOp, WireMsgType.telemetryTick.rawValue)
        XCTAssertEqual(String(data: sBody, encoding: .utf8), "ok")
    }

    // MARK: - 3. 0x01 HELLO_ATLAS

    func testDecodeHelloAtlasValidUtf8AndFailureBounds() {
        let world = "GTNH 2.9.0 — Stargate Base ★"
        let nameBytes = Data(world.utf8)
        let fakePng = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        var payload = Data()
        appendU32(&payload, 2)
        appendU32(&payload, 2048)
        appendU32(&payload, 2048)
        appendU16(&payload, 32)
        appendU16(&payload, 51)
        appendU32(&payload, UInt32(nameBytes.count))
        payload.append(nameBytes)
        appendU32(&payload, UInt32(fakePng.count))
        payload.append(fakePng)

        guard let pkt = WireDecoder.decodeHelloAtlas(payload) else {
            return XCTFail("Expected valid HELLO_ATLAS decode")
        }
        XCTAssertEqual(pkt.protocolVersion, 2)
        XCTAssertEqual(pkt.width, 2048)
        XCTAssertEqual(pkt.height, 2048)
        XCTAssertEqual(pkt.tilePx, 32)
        XCTAssertEqual(pkt.tilesPerRow, 51)
        XCTAssertEqual(pkt.worldName, world)
        XCTAssertEqual(pkt.pngData, fakePng)

        // Truncated header (< 24B)
        XCTAssertNil(WireDecoder.decodeHelloAtlas(Data(repeating: 0, count: 23)))

        // Excessively large nameLen (> 4096) rejected
        var badName = Data()
        appendU32(&badName, 2); appendU32(&badName, 2048); appendU32(&badName, 2048)
        appendU16(&badName, 32); appendU16(&badName, 51)
        appendU32(&badName, 5000)
        badName.append(Data(repeating: 0x41, count: 64))
        XCTAssertNil(WireDecoder.decodeHelloAtlas(badName))

        // PNG length overflow rejected
        var badPng = Data()
        appendU32(&badPng, 2); appendU32(&badPng, 2048); appendU32(&badPng, 2048)
        appendU16(&badPng, 32); appendU16(&badPng, 51)
        appendU32(&badPng, 1); badPng.append(0x41)
        appendU32(&badPng, 999)
        badPng.append(Data([1, 2, 3]))
        XCTAssertNil(WireDecoder.decodeHelloAtlas(badPng))
    }

    // MARK: - 4. 0x02 NEAR_SUBCHUNK_MESH (v1 & v2)

    func testDecodeNearSubchunkV1LegacyAndV2Validation() {
        // Legacy v1 (32-byte stride, no per-vertex color) -> defaults rawColors/colors to 0xFFFFFF
        var v1 = Data()
        appendI32(&v1, -1); appendI32(&v1, 3); appendI32(&v1, 2); appendI32(&v1, -5)
        v1.append(RenderLayer.euPower.rawValue)
        appendU32(&v1, 3); appendU32(&v1, 3)
        for i in 0..<3 {
            appendF32(&v1, Float(i)); appendF32(&v1, 1.0); appendF32(&v1, 0.0)
            appendF32(&v1, 0.0); appendF32(&v1, 1.0); appendF32(&v1, 0.0)
            appendF32(&v1, 0.25); appendF32(&v1, 0.75)
        }
        appendU32(&v1, 0); appendU32(&v1, 1); appendU32(&v1, 2)

        guard let pktV1 = WireDecoder.decodeNearSubchunk(v1) else {
            return XCTFail("Expected v1 subchunk decode")
        }
        XCTAssertEqual(pktV1.key, SubchunkKey(dim: -1, cx: 3, cy: 2, cz: -5, layer: .euPower))
        XCTAssertEqual(pktV1.colors, [0xFFFFFF, 0xFFFFFF, 0xFFFFFF])
        XCTAssertEqual(pktV1.rawColors, [0xFFFFFF, 0xFFFFFF, 0xFFFFFF])
        XCTAssertEqual(pktV1.indices, [0, 1, 2])

        // Invalid render layer (99) rejected
        var badLayer = v1
        badLayer[16] = 99
        XCTAssertNil(WireDecoder.decodeNearSubchunk(badLayer))

        // Non-multiple-of-3 index count rejected
        var badTri = v1
        var two = UInt32(2).littleEndian
        withUnsafeBytes(of: &two) { badTri.replaceSubrange(21..<25, with: $0) }
        XCTAssertNil(WireDecoder.decodeNearSubchunk(badTri))

        // NaN coordinate rejected
        var nanVert = v1
        var nanBits = Float.nan.bitPattern.littleEndian
        withUnsafeBytes(of: &nanBits) { nanVert.replaceSubrange(25..<29, with: $0) }
        XCTAssertNil(WireDecoder.decodeNearSubchunk(nanVert))

        // Truncated header (< 25B)
        XCTAssertNil(WireDecoder.decodeNearSubchunk(Data(repeating: 0, count: 24)))
    }

    // MARK: - 5. 0x03 DH_LOD_TILE_MESH (Compact Quads, Legacy v1 & 0xFF Block Atlas)

    func testDecodeDhCompactQuadStreamAllNormalsWaterAndMicroOffsets() {
        let quadCount = 2
        let vCount = quadCount * 4
        var payload = Data()
        appendI32(&payload, 0)      // dim
        payload.append(4)           // tier 4 (512 blocks)
        appendI32(&payload, -2)     // rx
        appendI32(&payload, 5)      // rz
        appendU32(&payload, UInt32(vCount))
        appendU32(&payload, WireDecoder.dhCompactQuadFlag | UInt32(quadCount))

        // Quad 0: Land UP face (normalIdx=0), microX=1 (+0.01), microZ=2 (-0.01), texTileId=17, sky=15, blk=4
        let landFlags: UInt8 = 0 | (1 << 3) | (2 << 5)
        for i in 0..<4 {
            appendI16(&payload, Int16(10 + i))
            appendI16(&payload, 64)
            appendI16(&payload, Int16(20 + i))
            payload.append(contentsOf: [128, 192, 64]) // RGB
            payload.append(17)                          // texTileId
            payload.append((15 << 4) | 4)               // packedLight
            payload.append(landFlags)
        }
        // Quad 1: Water EAST face (normalIdx=4), isWater=0x80 -> fy = iy - 0.0711, v0 = 0
        let waterFlags: UInt8 = 4 | 0x80
        for i in 0..<4 {
            appendI16(&payload, Int16(30 + i))
            appendI16(&payload, 62)
            appendI16(&payload, Int16(40 + i))
            payload.append(contentsOf: [40, 100, 210])
            payload.append(99) // Must be forced to 0 for water!
            payload.append((15 << 4) | 0)
            payload.append(waterFlags)
        }

        guard let pkt = WireDecoder.decodeDhLodTileMesh(payload) else {
            return XCTFail("Expected compact DH quad stream to decode")
        }
        XCTAssertEqual(pkt.key, DhLodKey(dim: 0, tier: 4, rx: -2, rz: 5))
        XCTAssertEqual(pkt.key.tileBlocks, 512)
        XCTAssertEqual(pkt.quadCount, 2)
        XCTAssertNil(pkt.legacyIndices)
        XCTAssertEqual(pkt.vertices.count, 8)

        // Verify land vertex 0 micro-offsets, texTileId, blockLight, and planar UV1
        let v0 = pkt.vertices[0]
        XCTAssertEqual(v0.px, 10.01, accuracy: 0.0005)
        XCTAssertEqual(v0.py, 64.0, accuracy: 0.0005)
        XCTAssertEqual(v0.pz, 19.99, accuracy: 0.0005)
        XCTAssertEqual(Float(v0.v0), 17.0, accuracy: 0.01)
        XCTAssertEqual(Float(v0.u0), 4.0 / 15.0, accuracy: 0.01)
        XCTAssertEqual(Float(v0.u1), 10.0, accuracy: 0.1)
        XCTAssertEqual(Float(v0.v1), 20.0, accuracy: 0.1)

        // Verify water vertex 4 lowered Y offset and neutral texTileId 0
        let w0 = pkt.vertices[4]
        XCTAssertEqual(w0.py, 62.0 - 0.0711, accuracy: 0.001)
        XCTAssertEqual(Float(w0.v0), 0.0, accuracy: 0.001)

        // Tier out of range (0 or 7) rejected
        var badTier = payload
        badTier[4] = 0
        XCTAssertNil(WireDecoder.decodeDhLodTileMesh(badTier))
        badTier[4] = 7
        XCTAssertNil(WireDecoder.decodeDhLodTileMesh(badTier))

        // Mismatched vCount != quadCount * 4 rejected
        var badVCount = payload
        var wrongV = UInt32(5).littleEndian
        withUnsafeBytes(of: &wrongV) { badVCount.replaceSubrange(13..<17, with: $0) }
        XCTAssertNil(WireDecoder.decodeDhLodTileMesh(badVCount))
    }

    func testDecodeDhBlockAtlasMarkerAndBounds() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4, 5])
        var payload = Data()
        appendI32(&payload, 0)
        payload.append(WireDecoder.dhAtlasTierMarker) // 0xFF
        appendI32(&payload, 256)
        appendI32(&payload, 256)
        appendU32(&payload, UInt32(png.count))
        appendU32(&payload, 0)
        payload.append(png)

        XCTAssertEqual(WireDecoder.decodeDhBlockAtlas(payload), png)
        // Normal tier tile is NOT a block atlas
        var notAtlas = payload
        notAtlas[4] = 1
        XCTAssertNil(WireDecoder.decodeDhBlockAtlas(notAtlas))
        // Truncated PNG length rejected
        XCTAssertNil(WireDecoder.decodeDhBlockAtlas(payload.prefix(payload.count - 2)))
    }

    // MARK: - 6. 0x04 MESH_UNLOAD, 0x0C ATLAS_TILE_PATCH, 0x05 ENTITY_BATCH

    func testDecodeMeshUnloadAndAtlasPatchEdgeCases() {
        var unload = Data()
        unload.append(1) // DH tile unload
        appendI32(&unload, -1)
        appendI32(&unload, -12)
        appendI32(&unload, 3)
        appendI32(&unload, 44)
        guard let pkt = WireDecoder.decodeMeshUnload(unload) else {
            return XCTFail("Expected valid MESH_UNLOAD")
        }
        XCTAssertEqual(pkt.kind, 1)
        XCTAssertEqual(pkt.dim, -1)
        XCTAssertEqual(pkt.x, -12)
        XCTAssertEqual(pkt.yOrTier, 3)
        XCTAssertEqual(pkt.z, 44)
        XCTAssertNil(WireDecoder.decodeMeshUnload(unload.prefix(16)))

        // Empty / 1-byte / mid-truncated patch batches degrade safely without crashing
        XCTAssertTrue(WireDecoder.decodeAtlasTilePatches(Data()).isEmpty)
        XCTAssertTrue(WireDecoder.decodeAtlasTilePatches(Data([1])).isEmpty)
        var partialBatch = Data()
        appendU16(&partialBatch, 2)
        // First patch valid
        appendU16(&partialBatch, 0); appendU16(&partialBatch, 0); appendU16(&partialBatch, 40); appendU16(&partialBatch, 40)
        appendU32(&partialBatch, 4); partialBatch.append(contentsOf: [1, 2, 3, 4])
        // Second patch claims 100 bytes but only 2 remain -> stops cleanly after patch 1
        appendU16(&partialBatch, 40); appendU16(&partialBatch, 0); appendU16(&partialBatch, 40); appendU16(&partialBatch, 40)
        appendU32(&partialBatch, 100); partialBatch.append(contentsOf: [5, 6])
        let patches = WireDecoder.decodeAtlasTilePatches(partialBatch)
        XCTAssertEqual(patches.count, 1)
        XCTAssertEqual(patches[0].width, 40)

        // Truncated player beacon (< 20B) returns nil; 25B partial extended falls back to lookBlock == nil
        XCTAssertNil(WireDecoder.decodePlayerBeacon(Data(repeating: 0, count: 19)))
        var partialExt = Data(repeating: 0, count: 25)
        partialExt[20] = 1
        let decodedPartial = WireDecoder.decodePlayerBeacon(partialExt)
        XCTAssertNotNil(decodedPartial)
        XCTAssertNil(decodedPartial?.lookBlock)
    }

    // MARK: - 7. Outbound Encoders (0x07, 0x08, 0x0A) & InspectResult

    func testCameraFocusBitfieldsInspectAndClientPerfEncoders() throws {
        // Test all 4 combinations of (immersive, useBaseAnchor) with default advertiseLz4 = true (bit 0x04 set)
        // and explicit advertiseLz4 = false (legacy 0x00..0x03).
        let cases: [(Bool, Bool, UInt8)] = [
            (false, false, 0x00),
            (true, false, 0x01),
            (false, true, 0x02),
            (true, true, 0x03)
        ]
        for (imm, base, baseModeBits) in cases {
            let dhFlags: UInt8 = (DhDistancePreset.mega512.rawValue & 0x0F) | ((DhQualityPreset.maxCapped.rawValue & 0x03) << 4)
            let frame = WireDecoder.encodeCameraFocus(
                dim: 1, x: -50.5, y: 72.0, z: 120.25,
                immersive: imm, nearRadius: 4, dhFlags: dhFlags, useBaseAnchor: base
            )
            guard let (msgType, payload) = WireDecoder.decodeHeader(frame) else {
                return XCTFail("Failed decoding cameraFocus frame")
            }
            XCTAssertEqual(msgType, WireMsgType.cameraFocus.rawValue)
            XCTAssertEqual(payload.count, 19)
            XCTAssertEqual(payload[16], baseModeBits | WireDecoder.cameraFocusSupportsLz4Flag)
            XCTAssertEqual(payload[17], 4)
            XCTAssertEqual(payload[18], dhFlags)

            let noLz4Frame = WireDecoder.encodeCameraFocus(
                dim: 1, x: -50.5, y: 72.0, z: 120.25,
                immersive: imm, nearRadius: 4, dhFlags: dhFlags, useBaseAnchor: base,
                advertiseLz4: false
            )
            guard let (_, noLz4Payload) = WireDecoder.decodeHeader(noLz4Frame) else {
                return XCTFail("Failed decoding non-LZ4 cameraFocus frame")
            }
            XCTAssertEqual(noLz4Payload[16], baseModeBits)
        }

        // InspectRequest JSON round-trip
        guard let reqFrame = WireDecoder.encodeInspectRequest(dim: -1, fx: 10.5, fy: 64.5, fz: -20.5),
              let (reqType, reqPayload) = WireDecoder.decodeHeader(reqFrame) else {
            return XCTFail("Failed encoding inspectRequest")
        }
        XCTAssertEqual(reqType, WireMsgType.inspectRequest.rawValue)
        let decodedReq = try JSONDecoder().decode(InspectRequestPayload.self, from: reqPayload)
        XCTAssertEqual(decodedReq.dim, -1)
        XCTAssertEqual(decodedReq.fx, 10.5, accuracy: 0.001)
        XCTAssertEqual(decodedReq.fy, 64.5, accuracy: 0.001)
        XCTAssertEqual(decodedReq.fz, -20.5, accuracy: 0.001)

        // ClientPerf JSON uses exact `rssMB` casing required by Rust/Java bridges
        let snap = ClientPerfSnapshot(
            timestampMs: 1_700_000_000_000,
            fps: 89.9, avgFrameMs: 11.12, p95FrameMs: 11.8, maxFrameMs: 13.4,
            rssMB: 512.5, activeMeshes: 48, activeTriangles: 145_000, pendingMeshes: 2,
            mode: "immersive", xrayFilter: "All|stock-mtlx", maxY: 256, thermalState: "nominal"
        )
        guard let perfFrame = WireDecoder.encodeClientPerf(snap),
              let (perfType, perfPayload) = WireDecoder.decodeHeader(perfFrame) else {
            return XCTFail("Failed encoding clientPerf")
        }
        XCTAssertEqual(perfType, WireMsgType.clientPerf.rawValue)
        let perfStr = String(data: perfPayload, encoding: .utf8) ?? ""
        XCTAssertTrue(perfStr.contains("\"rssMB\":512.5"))
        XCTAssertEqual(try JSONDecoder().decode(ClientPerfSnapshot.self, from: perfPayload), snap)

        // InspectResult.strippingWailaImage removes base64 image while keeping all metadata
        let res = InspectResult(
            x: 1, y: 2, z: 3, meta: 4,
            name: "EBF", mod: "GregTech", category: "Machine",
            status: "Running", statusColor: "#22C55E",
            progress: 0.75, progressText: "75%", euText: "512 EU/t",
            lines: ["Line 1"], items: ["Steel"],
            wailaImage: "iVBORw0KGgo=", wailaImageWidth: 100, wailaImageHeight: 40,
            wailaError: nil, validateId: "v1", isValid: true
        )
        let stripped = res.strippingWailaImage()
        XCTAssertNil(stripped.wailaImage)
        XCTAssertNil(stripped.wailaImageWidth)
        XCTAssertNil(stripped.wailaImageHeight)
        XCTAssertEqual(stripped.name, "EBF")
        XCTAssertEqual(stripped.validateId, "v1")
        XCTAssertEqual(stripped.euText, "512 EU/t")
    }

    // MARK: - 8. BridgeClient Normalization, Backoff & State Transitions

    @MainActor
    func testBridgeClientHostNormalizationBackoffAndInvalidHostGuard() {
        let savedHost = UserDefaults.standard.string(forKey: "gtnh.bridge.hostAddress")
        let savedAuto = UserDefaults.standard.object(forKey: "gtnh.bridge.autoReconnect")
        defer {
            if let savedHost { UserDefaults.standard.set(savedHost, forKey: "gtnh.bridge.hostAddress") }
            else { UserDefaults.standard.removeObject(forKey: "gtnh.bridge.hostAddress") }
            if let savedAuto { UserDefaults.standard.set(savedAuto, forKey: "gtnh.bridge.autoReconnect") }
            else { UserDefaults.standard.removeObject(forKey: "gtnh.bridge.autoReconnect") }
        }

        // URL normalization cases
        XCTAssertEqual(BridgeClient.normalizeWebSocketURL(from: "192.168.1.99:8765")?.absoluteString, "ws://192.168.1.99:8765/ws")
        XCTAssertEqual(BridgeClient.normalizeWebSocketURL(from: "  ws://10.0.0.5:8765/ws  ")?.absoluteString, "ws://10.0.0.5:8765/ws")
        XCTAssertEqual(BridgeClient.normalizeWebSocketURL(from: "WSS://my-pc.local:8765/ws/")?.absoluteString, "ws://my-pc.local:8765/ws")
        XCTAssertEqual(BridgeClient.normalizeWebSocketURL(from: "192.168.1.10:8765///")?.absoluteString, "ws://192.168.1.10:8765/ws")
        XCTAssertNil(BridgeClient.normalizeWebSocketURL(from: ""))
        XCTAssertNil(BridgeClient.normalizeWebSocketURL(from: "   "))
        XCTAssertNil(BridgeClient.normalizeWebSocketURL(from: "ws:///ws"))
        XCTAssertNil(BridgeClient.normalizeWebSocketURL(from: "bad host:8765"))

        // Exponential backoff progression: 2 -> 4 -> 8 -> 15 cap
        XCTAssertEqual(BridgeClient.reconnectDelaySeconds(attempt: 1), 2)
        XCTAssertEqual(BridgeClient.reconnectDelaySeconds(attempt: 2), 4)
        XCTAssertEqual(BridgeClient.reconnectDelaySeconds(attempt: 3), 8)
        XCTAssertEqual(BridgeClient.reconnectDelaySeconds(attempt: 4), 15)
        XCTAssertEqual(BridgeClient.reconnectDelaySeconds(attempt: 9), 15)

        // State transitions on invalid host + toggling autoReconnectEnabled
        let client = BridgeClient()
        client.hostAddress = "   "
        client.connect()
        XCTAssertEqual(client.statusText, "Invalid host")
        XCTAssertFalse(client.isConnecting)
        XCTAssertFalse(client.isConnected)
        XCTAssertFalse(client.isReconnecting)

        client.isReconnecting = true
        client.autoReconnectEnabled = false
        XCTAssertFalse(client.isReconnecting)
        XCTAssertEqual(client.statusText, "Disconnected")
    }

    // MARK: - 9. Domain 2 Hardening Regressions (Exact v1/v2 Size, Beacon NaN, Validate dim, connectIfIdle)

    func testDecodeNearSubchunkRejectsTruncatedV2MisreadAsV1() {
        // Build a valid v2 subchunk (3 verts * 36B + 3 indices * 4B + 25B = 145B; v1 would be 133B)
        var v2 = Data()
        appendI32(&v2, 0); appendI32(&v2, 1); appendI32(&v2, 2); appendI32(&v2, 3)
        v2.append(RenderLayer.opaque.rawValue)
        appendU32(&v2, 3); appendU32(&v2, 3)
        for i in 0..<3 {
            appendF32(&v2, Float(i)); appendF32(&v2, 64.0); appendF32(&v2, 0.0)
            appendF32(&v2, 0.0); appendF32(&v2, 1.0); appendF32(&v2, 0.0)
            appendF32(&v2, 0.5); appendF32(&v2, 0.5)
            v2.append(contentsOf: [200, 200, 200, 255])
        }
        appendU32(&v2, 0); appendU32(&v2, 1); appendU32(&v2, 2)
        XCTAssertEqual(v2.count, 145)
        XCTAssertNotNil(WireDecoder.decodeNearSubchunk(v2))

        // Truncated v2 falling between expectedV1 (133B) and expectedV2 (145B) MUST return nil (never misread as v1)
        let truncatedBetween = v2.prefix(139)
        XCTAssertNil(WireDecoder.decodeNearSubchunk(truncatedBetween))

        // Trailing extra bytes past expectedV2 MUST also return nil
        var padded = v2
        padded.append(0x00)
        XCTAssertNil(WireDecoder.decodeNearSubchunk(padded))
    }

    func testDecodePlayerBeaconRejectsNonFiniteCoordinatesAndYaw() {
        func buildBeacon(x: Float, y: Float, z: Float, yaw: Float) -> Data {
            var d = Data()
            appendI32(&d, 0)
            appendF32(&d, x)
            appendF32(&d, y)
            appendF32(&d, z)
            appendF32(&d, yaw)
            return d
        }
        XCTAssertNotNil(WireDecoder.decodePlayerBeacon(buildBeacon(x: 1.0, y: 64.0, z: -2.0, yaw: 90.0)))
        XCTAssertNil(WireDecoder.decodePlayerBeacon(buildBeacon(x: .nan, y: 64.0, z: 0.0, yaw: 0.0)))
        XCTAssertNil(WireDecoder.decodePlayerBeacon(buildBeacon(x: 0.0, y: .infinity, z: 0.0, yaw: 0.0)))
        XCTAssertNil(WireDecoder.decodePlayerBeacon(buildBeacon(x: 0.0, y: 64.0, z: -.infinity, yaw: 0.0)))
        XCTAssertNil(WireDecoder.decodePlayerBeacon(buildBeacon(x: 0.0, y: 64.0, z: 0.0, yaw: .nan)))
    }

    func testValidateRequestOptionalDimEncoding() throws {
        // Omitting dim keeps backward-compatible JSON with no "dim" key
        guard let noDimFrame = WireDecoder.encodeValidateRequest(
            validateId: "v-no-dim", x: 10, y: 64, z: -20, expectedName: "EBF", liveRefresh: false
        ), let (op1, payload1) = WireDecoder.decodeHeader(noDimFrame) else {
            return XCTFail("Expected validate frame without dim")
        }
        XCTAssertEqual(op1, WireMsgType.inspectRequest.rawValue)
        let obj1 = try JSONSerialization.jsonObject(with: payload1) as? [String: Any]
        XCTAssertEqual(obj1?["validateId"] as? String, "v-no-dim")
        XCTAssertNil(obj1?["dim"])
        XCTAssertNil(obj1?["liveRefresh"])

        // Supplying dim encodes exact Int32 dimension alongside liveRefresh
        guard let dimFrame = WireDecoder.encodeValidateRequest(
            validateId: "v-nether", x: -12, y: 70, z: 34, expectedName: "Lava Boiler", liveRefresh: true, dim: -1
        ), let (op2, payload2) = WireDecoder.decodeHeader(dimFrame) else {
            return XCTFail("Expected validate frame with dim")
        }
        XCTAssertEqual(op2, WireMsgType.inspectRequest.rawValue)
        let obj2 = try JSONSerialization.jsonObject(with: payload2) as? [String: Any]
        XCTAssertEqual(obj2?["validateId"] as? String, "v-nether")
        XCTAssertEqual(obj2?["dim"] as? Int, -1)
        XCTAssertEqual(obj2?["liveRefresh"] as? Bool, true)
    }

    @MainActor
    func testBridgeClientConnectIfIdleAndNormalizationGuards() {
        let savedHost = UserDefaults.standard.string(forKey: "gtnh.bridge.hostAddress")
        let savedAuto = UserDefaults.standard.object(forKey: "gtnh.bridge.autoReconnect")
        defer {
            if let savedHost { UserDefaults.standard.set(savedHost, forKey: "gtnh.bridge.hostAddress") }
            else { UserDefaults.standard.removeObject(forKey: "gtnh.bridge.hostAddress") }
            if let savedAuto { UserDefaults.standard.set(savedAuto, forKey: "gtnh.bridge.autoReconnect") }
            else { UserDefaults.standard.removeObject(forKey: "gtnh.bridge.autoReconnect") }
        }

        // Leading slash after scheme must be rejected, trailing slashes after /ws stripped cleanly
        XCTAssertNil(BridgeClient.normalizeWebSocketURL(from: "ws:///foo"))
        XCTAssertEqual(BridgeClient.normalizeWebSocketURL(from: "WSS://my-pc.local:8765/ws//")?.absoluteString, "ws://my-pc.local:8765/ws")

        // connectIfIdle() connects when completely idle (invalid host transitions statusText to "Invalid host")
        let client = BridgeClient()
        client.hostAddress = "   "
        client.connectIfIdle()
        XCTAssertEqual(client.statusText, "Invalid host")

        // After manual disconnect(), connectIfIdle() MUST NOT override userRequestedDisconnect
        client.disconnect()
        XCTAssertEqual(client.statusText, "Disconnected")
        client.connectIfIdle()
        XCTAssertEqual(client.statusText, "Disconnected")

        // While reconnecting or connecting, connectIfIdle() MUST be a no-op
        let client2 = BridgeClient()
        client2.hostAddress = "   "
        client2.isReconnecting = true
        client2.connectIfIdle()
        XCTAssertEqual(client2.statusText, "Disconnected")

        // Contract APIs compile & no-op safely while disconnected
        client2.sendActiveCameraFocus()
        client2.sendValidateRequest(validateId: "v-1", x: 0, y: 64, z: 0, expectedName: "Test", liveRefresh: true, dim: -1)
        client2.dismissInspector()
    }

    // MARK: - 10. Raw LZ4 Wire Codec & 0x80 Framing + Headless Native WAILA & Wave 3 Models

    func testRawLz4BlockRoundTripsHeaderDecompressionAndCorruptInputRejection() {
        // 1. Empty, tiny (< 13B), exact 15B literal extension, RLE overlapping (offset=1 & offset=4), random, and >64KB window
        var pseudoRandom = Data(capacity: 2048)
        var seed: UInt32 = 0x1234_5678
        for _ in 0..<2048 {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            pseudoRandom.append(UInt8((seed >> 24) & 0xFF))
        }

        var periodicMesh = Data(capacity: 8192)
        for i in 0..<2048 {
            let pattern: [UInt8] = [UInt8(i & 0x03), 0x40, 0x80, 0xFF]
            periodicMesh.append(contentsOf: pattern)
        }

        var slidingWindow72K = Data(capacity: 72_000)
        for i in 0..<72_000 {
            slidingWindow72K.append(UInt8((i / 16) & 0xFF))
        }

        let corpora: [Data] = [
            Data(),
            Data([0x7F]),
            Data("GTNHVision12".utf8),
            Data("Exactly15Bytes!".utf8),
            Data(repeating: 0xAB, count: 4096), // offset = 1 overlapping RLE
            periodicMesh,                       // offset = 4..16 overlapping & long matches
            pseudoRandom,                       // incompressible literal-heavy stream
            slidingWindow72K                    // > 65,535-byte back-reference clamp
        ]

        for sample in corpora {
            let compressed = WireDecoder.compressLz4RawBlock(sample)
            if sample.count == 4096 && sample.first == 0xAB {
                XCTAssertLessThan(compressed.count, 64, "4KB RLE block should compress < 64B")
            }
            guard let roundTripped = WireDecoder.decompressLz4RawBlock(compressed, uncompressedCount: sample.count) else {
                return XCTFail("Failed LZ4 round-trip for sample of \(sample.count) bytes")
            }
            XCTAssertEqual(roundTripped, sample)
        }

        // 2. Full 0x80 WireDecoder.decodeHeader framing (including non-zero Data slice)
        var subchunkPayload = Data()
        appendI32(&subchunkPayload, 0); appendI32(&subchunkPayload, -4); appendI32(&subchunkPayload, 5); appendI32(&subchunkPayload, 7)
        subchunkPayload.append(RenderLayer.opaque.rawValue)
        appendU32(&subchunkPayload, 3); appendU32(&subchunkPayload, 3)
        for i in 0..<3 {
            appendF32(&subchunkPayload, Float(i)); appendF32(&subchunkPayload, 64.0); appendF32(&subchunkPayload, 2.0)
            appendF32(&subchunkPayload, 0.0); appendF32(&subchunkPayload, 1.0); appendF32(&subchunkPayload, 0.0)
            appendF32(&subchunkPayload, 0.25); appendF32(&subchunkPayload, 0.5)
            subchunkPayload.append(contentsOf: [220, 220, 220, 255])
        }
        appendU32(&subchunkPayload, 0); appendU32(&subchunkPayload, 1); appendU32(&subchunkPayload, 2)

        let lz4Frame = WireDecoder.encodeLz4Frame(msgType: WireMsgType.nearSubchunkMesh.rawValue, payload: subchunkPayload)
        XCTAssertEqual(lz4Frame[0], WireMsgType.nearSubchunkMesh.rawValue | 0x80)

        var slicedBuf = Data([0x99, 0x88, 0x77])
        slicedBuf.append(lz4Frame)
        guard let (decodedType, decodedPayload) = WireDecoder.decodeHeader(slicedBuf[3...]) else {
            return XCTFail("Expected 0x82 LZ4 subchunk frame to decode from slice")
        }
        XCTAssertEqual(decodedType, WireMsgType.nearSubchunkMesh.rawValue)
        XCTAssertEqual(decodedPayload, subchunkPayload)
        XCTAssertNotNil(WireDecoder.decodeNearSubchunk(decodedPayload))

        // 3. Malformed & adversarial LZ4 inputs MUST return nil safely
        // 3a. 0x80 frame with outerPayloadLen < 4
        let shortOuter = wrapFrame(0x82, payload: Data([1, 2, 3]))
        XCTAssertNil(WireDecoder.decodeHeader(shortOuter))

        // 3b. 0x80 frame claiming > 64 MB uncompressed size
        var hugeClaim = Data()
        appendU32(&hugeClaim, UInt32(WireDecoder.maxLz4UncompressedBytes + 1))
        hugeClaim.append(0x00)
        XCTAssertNil(WireDecoder.decodeHeader(wrapFrame(0x82, payload: hugeClaim)))

        // 3c. Illegal zero back-offset (1 literal 'A', matchLen=4, backOffset=0)
        let zeroOffsetBlock = Data([0x10, 0x41, 0x00, 0x00])
        XCTAssertNil(WireDecoder.decompressLz4RawBlock(zeroOffsetBlock, uncompressedCount: 5))

        // 3d. Out-of-bounds back-offset > dIdx (1 literal 'A', backOffset=5 > dIdx=1)
        let oobOffsetBlock = Data([0x10, 0x41, 0x05, 0x00])
        XCTAssertNil(WireDecoder.decompressLz4RawBlock(oobOffsetBlock, uncompressedCount: 5))

        // 3e. Truncated literal run (claims 8 literals, only 2 follow)
        let truncatedLit = Data([0x80, 0x41, 0x42])
        XCTAssertNil(WireDecoder.decompressLz4RawBlock(truncatedLit, uncompressedCount: 8))

        // 3f. Truncated 1-byte match offset after literal
        let truncatedOffset = Data([0x10, 0x41, 0x01])
        XCTAssertNil(WireDecoder.decompressLz4RawBlock(truncatedOffset, uncompressedCount: 5))

        // 3g. Output length mismatch (too small or too large vs actual decompressed bytes)
        let validCompressed = WireDecoder.compressLz4RawBlock(Data("Hello GTNH LZ4 World!".utf8))
        XCTAssertNil(WireDecoder.decompressLz4RawBlock(validCompressed, uncompressedCount: 5))
        XCTAssertNil(WireDecoder.decompressLz4RawBlock(validCompressed, uncompressedCount: 999))
        XCTAssertNil(WireDecoder.decompressLz4RawBlock(Data([0x10, 0x41]), uncompressedCount: 0))

        // 3h. Canonical Yann Collet raw LZ4 vector ("ABCDABCDABCDEFGHI") & non-zero final match nibble rejection
        let canonicalVector = Data([0x44, 0x41, 0x42, 0x43, 0x44, 0x04, 0x00, 0x50, 0x45, 0x46, 0x47, 0x48, 0x49])
        XCTAssertEqual(
            WireDecoder.decompressLz4RawBlock(canonicalVector, uncompressedCount: 17),
            Data("ABCDABCDABCDEFGHI".utf8)
        )
        let badFinalMatchNibble = Data([0x51, 0x48, 0x45, 0x4C, 0x4C, 0x4F])
        XCTAssertNil(WireDecoder.decompressLz4RawBlock(badFinalMatchNibble, uncompressedCount: 5))
    }

    func testHeadlessNativeInspectResultAndWave3AssignedBlockMetricDecoding() throws {
        let inspectJson = Data(#"""
        {
          "x": -240, "y": 65, "z": 132, "meta": 2,
          "name": "§bElectric Blast Furnace",
          "mod": "GregTech",
          "category": "Multiblock Machine",
          "status": "Running",
          "statusColor": "#22C55E",
          "progress": 0.62,
          "progressText": "12.4s / 20.0s",
          "euText": "1,920 EU/t (HV)",
          "lines": ["§7Coil Tier: Kanthal (2,701 K)", " Muffler: Clean", "Problems: 0"],
          "items": ["2x Steel Ingot", "Tiny Dark Ashes"],
          "headlessNative": true
        }
        """#.utf8)

        let decoded = try JSONDecoder().decode(InspectResult.self, from: inspectJson)
        XCTAssertEqual(decoded.headlessNative, true)
        XCTAssertNil(decoded.wailaImage)
        XCTAssertEqual(decoded.strippingWailaImage().headlessNative, true)
        XCTAssertEqual(InspectorCardView.stripMinecraftCodes(decoded.name), "Electric Blast Furnace")
        XCTAssertEqual(InspectorCardView.stripMinecraftCodes(decoded.lines[0]), "Coil Tier: Kanthal (2,701 K)")
        XCTAssertEqual(
            InspectorCardView.categorySystemImage(category: decoded.category, mod: decoded.mod, name: decoded.name),
            "gearshape.2.fill"
        )

        let pollJson = Data(#"""
        {
          "widgetPoll": true,
          "blocks": [
            {
              "x": 12, "y": 68, "z": -44,
              "name": "Warded Jar",
              "status": "48 / 64",
              "modKind": "thaumcraft_jar",
              "extraLabel": "Ordo · 48/64",
              "customStoredNum": 48.0,
              "customCapacityNum": 64.0
            }
          ]
        }
        """#.utf8)

        let batch = try JSONDecoder().decode(WidgetPollBatch.self, from: pollJson)
        XCTAssertEqual(batch.blocks.count, 1)
        let jar = batch.blocks[0]
        XCTAssertEqual(jar.modKind, "thaumcraft_jar")
        XCTAssertEqual(jar.extraLabel, "Ordo · 48/64")
        XCTAssertEqual(jar.customStoredNum, 48.0)
        XCTAssertEqual(jar.customCapacityNum, 64.0)
    }
}
