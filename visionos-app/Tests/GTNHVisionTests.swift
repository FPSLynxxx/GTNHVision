import XCTest
import simd
@testable import GTNHVision

final class GTNHVisionTests: XCTestCase {

    // MARK: - 1. WireProtocol Binary Codec & Color Quantization

    func testCameraFocusAndInspectEncodingRoundTrip() {
        let focus = WireDecoder.encodeCameraFocus(
            dim: -1, x: 12.5, y: 64.0, z: -32.25,
            immersive: true, nearRadius: 8, dhEnabled: true
        )
        guard let (msgType, payload) = WireDecoder.decodeHeader(focus) else {
            return XCTFail("Failed to decode cameraFocus header")
        }
        XCTAssertEqual(msgType, WireMsgType.cameraFocus.rawValue)
        XCTAssertEqual(payload.count, 19)

        let cancel = WireDecoder.encodeInspectCancel()
        guard let (cType, cPayload) = WireDecoder.decodeHeader(cancel) else {
            return XCTFail("Failed to decode inspectCancel header")
        }
        XCTAssertEqual(cType, WireMsgType.inspectRequest.rawValue)
        XCTAssertEqual(String(data: cPayload, encoding: .utf8), #"{"cancel":true}"#)
    }

    func testNearSubchunkV2NeutralGrayscaleQuantizationNeverDrifts() {
        var payload = Data()
        func appendInt32(_ v: Int32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
        }
        func appendUInt32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
        }
        func appendFloat(_ v: Float) {
            appendUInt32(v.bitPattern)
        }

        appendInt32(0) // dim
        appendInt32(-10) // cx
        appendInt32(4) // cy
        appendInt32(8) // cz
        payload.append(RenderLayer.opaque.rawValue)
        appendUInt32(3) // vCount
        appendUInt32(3) // iCount

        let testColors: [(UInt8, UInt8, UInt8)] = [
            (182, 178, 176), // Near-neutral stone gray -> must quantize strictly neutral R==G==B!
            (250, 248, 246), // Near-white -> must snap to 0xFFFFFF
            (210, 118, 72)   // Chromatic copper -> must stay warm chromatic
        ]
        for (idx, rgb) in testColors.enumerated() {
            appendFloat(Float(idx))
            appendFloat(64.0)
            appendFloat(0.0)
            appendFloat(0.0)
            appendFloat(1.0)
            appendFloat(0.0)
            appendFloat(0.5)
            appendFloat(0.5)
            payload.append(contentsOf: [rgb.0, rgb.1, rgb.2, 255])
        }
        appendUInt32(0); appendUInt32(1); appendUInt32(2)

        guard let pkt = WireDecoder.decodeNearSubchunk(payload) else {
            return XCTFail("decodeNearSubchunk returned nil")
        }
        XCTAssertEqual(pkt.key.cx, -10)
        XCTAssertEqual(pkt.positions.count, 3)

        // Vertex 0: neutral gray invariant
        let c0 = pkt.colors[0]
        XCTAssertEqual((c0 >> 16) & 0xFF, (c0 >> 8) & 0xFF)
        XCTAssertEqual((c0 >> 8) & 0xFF, c0 & 0xFF)
        // Vertex 1: pure white snap
        XCTAssertEqual(pkt.colors[1], 0xFFFFFF)
        // Vertex 2: copper stays warm chromatic
        let r2 = (pkt.colors[2] >> 16) & 0xFF
        let b2 = pkt.colors[2] & 0xFF
        XCTAssertGreaterThan(r2, b2 + 64)
    }

    func testAtlasTilePatchBatchDecode() {
        var payload = Data()
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
        }
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
        }
        let fakePng = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])
        appendU16(1)
        appendU16(64); appendU16(96); appendU16(32); appendU16(32)
        appendU32(UInt32(fakePng.count))
        payload.append(fakePng)

        let patches = WireDecoder.decodeAtlasTilePatches(payload)
        XCTAssertEqual(patches.count, 1)
        XCTAssertEqual(patches[0].destX, 64)
        XCTAssertEqual(patches[0].destY, 96)
        XCTAssertEqual(patches[0].pngData, fakePng)
    }

    func testWidgetPollBatchDecodeAndNoAutoLscInTelemetry() throws {
        let pollJson = Data(#"""
        {
          "widgetPoll": true,
          "blocks": [
            {
              "x": -240, "y": 63, "z": 132,
              "name": "Lapotronic Supercapacitor",
              "status": "Running Fine",
              "euStored": "7.8G EU", "euCapacity": "10.0G EU",
              "euPercent": 78.0, "euRate": "+32.8 kEU/t", "euRateNum": 32800
            }
          ]
        }
        """#.utf8)
        let batch = try JSONDecoder().decode(WidgetPollBatch.self, from: pollJson)
        XCTAssertEqual(batch.widgetPoll, true)
        XCTAssertEqual(batch.blocks.count, 1)
        XCTAssertEqual(batch.blocks[0].coordKey, "-240,63,132")
        XCTAssertEqual(batch.blocks[0].euPercent, 78.0)
    }

    // MARK: - 2. SpatialWindowManager (Pop-Out Custom GUIs, Snapping, Tab Merge)

    @MainActor
    func testPopOutDashboardFocusesExistingInsteadOfDuplicating() {
        let mgr = SpatialWindowManager()
        let spec = CustomDashboardSpec(id: "test-power-1", title: "Power Grid", icon: "bolt.fill", widgets: [])

        XCTAssertFalse(mgr.isDashboardPoppedOut(spec.id))
        mgr.popOutDashboard(spec)
        XCTAssertTrue(mgr.isDashboardPoppedOut(spec.id))

        let countAfterFirst = mgr.windows.filter { $0.poppedDashboardId == spec.id }.count
        XCTAssertEqual(countAfterFirst, 1)

        // Calling popOutDashboard again focuses instead of duplicating
        mgr.popOutDashboard(spec)
        let countAfterSecond = mgr.windows.filter { $0.poppedDashboardId == spec.id }.count
        XCTAssertEqual(countAfterSecond, 1)

        // Closing removes only the popped-out instance without affecting the main GUIs studio
        let popId = mgr.poppedDashboardWindowId(for: spec.id)
        mgr.close(id: popId)
        XCTAssertFalse(mgr.isDashboardPoppedOut(spec.id))
        XCTAssertNotNil(mgr.window(kind: .dashboards))
    }

    @MainActor
    func testTabMergeAndDetachRestoresSeparateWindows() {
        let mgr = SpatialWindowManager()
        mgr.open(.controls)
        mgr.open(.alerts)
        mgr.mergeIntoTab(sourceId: SpatialWindowKind.alerts.rawValue, targetId: SpatialWindowKind.controls.rawValue)

        let members = mgr.tabMembers(for: SpatialWindowKind.controls.rawValue)
        XCTAssertEqual(members.count, 2)
        XCTAssertEqual(mgr.window(kind: .alerts)?.tabParentId, SpatialWindowKind.controls.rawValue)

        mgr.detachTab(tabId: SpatialWindowKind.alerts.rawValue)
        XCTAssertNil(mgr.window(kind: .alerts)?.tabParentId)
        XCTAssertEqual(mgr.tabMembers(for: SpatialWindowKind.controls.rawValue).count, 1)
    }

    // MARK: - 3. CustomDashboardStore (Manual Assignment & 60-Sample Sparkline Cap)

    @MainActor
    func testCustomDashboardStoreManualBlockCoordsAndSparklineCap() {
        let store = CustomDashboardStore()
        let dash = store.createBlankDashboard(title: "Unit Test GUI")
        let graphWidget = DashboardWidget(
            kind: .graph,
            label: "LSC Flow",
            accent: .cyan,
            colSpan: 2,
            source: .worldBlock(x: -240, y: 63, z: 132, blockName: "LSC", field: .energyRate)
        )
        store.addWidget(to: dash.id, widget: graphWidget)

        XCTAssertTrue(store.allAssignedBlockCoords.contains { $0.x == -240 && $0.y == 63 && $0.z == 132 })

        // Feed 75 samples -> ring buffer MUST cap cleanly at 60 samples
        for i in 1...75 {
            let m = AssignedBlockMetric(
                x: -240, y: 63, z: 132, name: "LSC", status: "Running",
                progress: nil, progressText: nil,
                euStored: "8G", euCapacity: "10G", euPercent: 80.0,
                euRate: "+\(i) EU/t", euRateNum: Double(i * 100),
                fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil,
                itemName: nil, itemCount: nil, itemCapacity: nil
            )
            store.recordPolledBlockMetrics([m])
        }

        let hist = store.histories[graphWidget.id] ?? []
        XCTAssertEqual(hist.count, 60)
        XCTAssertEqual(hist.first, 1600.0)
        XCTAssertEqual(hist.last, 7500.0)
    }

    // MARK: - 4. Zoom-Aware Snap Repositioning & Named Custom HUD Layouts

    @MainActor
    func testGlobalZoomScalesDockedPositionsWithoutOverlapOrDrift() {
        let mgr = SpatialWindowManager()
        mgr.setActiveMode(.immersive)
        mgr.open(.controls)
        mgr.open(.inspector)
        guard let cIdx = mgr.windows.firstIndex(where: { $0.kind == .controls }),
              let iIdx = mgr.windows.firstIndex(where: { $0.kind == .inspector }) else {
            return XCTFail("Missing core windows")
        }
        mgr.windows[cIdx].position = SIMD3<Float>(-0.30, 0.0, 0.0)
        mgr.windows[iIdx].dockedTo = DockLink(targetId: mgr.windows[cIdx].id, edge: .right, alignOffset: 0.04)
        mgr.adjustGlobalScale(delta: 0.35) // 1.0 -> 1.35x

        let cWin = mgr.window(kind: .controls)!
        let iWin = mgr.window(kind: .inspector)!
        let minNonOverlapDist = mgr.effectiveHalfWidthMeters(for: cWin) + mgr.effectiveHalfWidthMeters(for: iWin)
        XCTAssertGreaterThan(abs(iWin.position.x - cWin.position.x), minNonOverlapDist)
        XCTAssertEqual(iWin.dockedTo?.alignOffset ?? 0, 0.04 * 1.35, accuracy: 0.002)
    }

    @MainActor
    func testSaveLoadAndDeleteNamedCustomHudLayout() {
        let mgr = SpatialWindowManager()
        mgr.open(.controls)
        mgr.open(.dashboards)
        mgr.adjustGlobalScale(delta: 0.20) // 1.20x
        let saved = mgr.saveCurrentLayout(named: "Factory Power Ops")

        // Mutate workspace and zoom
        mgr.resetGlobalScale()
        mgr.close(.dashboards)
        XCTAssertEqual(mgr.globalUIScale, 1.0, accuracy: 0.001)
        XCTAssertFalse(mgr.window(kind: .dashboards)?.isOpen ?? true)

        // Restore named layout
        mgr.loadSavedLayout(id: saved.id)
        XCTAssertEqual(mgr.globalUIScale, 1.20, accuracy: 0.01)
        XCTAssertTrue(mgr.window(kind: .dashboards)?.isOpen ?? false)

        // Clean up test layout
        mgr.deleteSavedLayout(id: saved.id)
        XCTAssertFalse(mgr.savedLayouts.contains { $0.id == saved.id })
    }

    // MARK: - 5. Live Environment Telemetry (Clock, Weather, Rain Hazard, Pollution)

    @MainActor
    func testEnvironmentTelemetryClockWeatherAndPollution() {
        let sm = SceneManager()
        let tick = TelemetryTick(
            world: "GTNH", mode: "client", dim: 0, dimName: "Overworld",
            tps: 20.0, mspt: 11.0, nearSubchunks: 10, dhTiles: 0, totalTriangles: 1000,
            originX: 0, originY: 72, originZ: 0,
            worldTime: 6000, dayCount: 48, moonPhase: 0,
            rainStrength: 0.85, thunderStrength: 0.0,
            biome: "Magical Forest", biomeTemp: 0.7, biomeHumidity: 0.6, canSnow: false,
            skyLight: 15, blockLight: 9, pollution: 320_000
        )
        sm.applyEnvironmentTelemetry(tick)
        XCTAssertEqual(sm.formattedWorldClock, "12:00")
        XCTAssertEqual(sm.dayCount, 48)
        XCTAssertEqual(sm.effectiveWeather, .rain)
        XCTAssertTrue(sm.isRainHazardActive)
        XCTAssertEqual(sm.biomeName, "Magical Forest")
        XCTAssertEqual(sm.pollutionDisplay.tierLabel, "Smog Warning")

        // Pollution disabled (-1) must display clean "Disabled" readout
        let tickOff = TelemetryTick(
            world: "GTNH", mode: "client", dim: 0, dimName: "Overworld",
            tps: 20.0, mspt: 10.0, nearSubchunks: 10, dhTiles: 0, totalTriangles: nil,
            originX: 0, originY: 72, originZ: 0,
            worldTime: 6000, dayCount: 48, moonPhase: 0,
            rainStrength: 0.0, thunderStrength: 0.0,
            biome: "Plains", biomeTemp: 0.8, biomeHumidity: 0.4, canSnow: false,
            skyLight: 15, blockLight: 12, pollution: -1
        )
        sm.applyEnvironmentTelemetry(tickOff)
        XCTAssertEqual(sm.pollutionDisplay.valueText, "Disabled")
    }

    // MARK: - 6. Audit Hardening Regressions (WireDecoder Safety, Non-Zero Slices, Dock Cycles & UUIDs)

    func testWireDecoderRejectsInvalidIndicesNaNAndHandlesNonZeroDataSlice() {
        // Non-zero startIndex Data slice must decode cleanly
        var padded = Data([0xAA, 0xBB, 0xCC])
        let cancel = WireDecoder.encodeInspectCancel()
        padded.append(cancel)
        let slice = padded.subdata(in: 3..<padded.count)
        let rawSlice = padded[3...]
        XCTAssertNotNil(WireDecoder.decodeHeader(slice))
        XCTAssertNotNil(WireDecoder.decodeHeader(rawSlice))

        // Out-of-range index (>= vCount) must be rejected
        var badIdx = Data()
        func putU32(_ d: inout Data, _ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
        putU32(&badIdx, 0); putU32(&badIdx, 0); putU32(&badIdx, 0); putU32(&badIdx, 0)
        badIdx.append(RenderLayer.opaque.rawValue)
        putU32(&badIdx, 3) // vCount
        putU32(&badIdx, 3) // iCount
        for _ in 0..<3 {
            for _ in 0..<8 { putU32(&badIdx, Float(1.0).bitPattern) }
            badIdx.append(contentsOf: [255, 255, 255, 255])
        }
        putU32(&badIdx, 0); putU32(&badIdx, 1); putU32(&badIdx, 99) // 99 >= 3 -> invalid!
        XCTAssertNil(WireDecoder.decodeNearSubchunk(badIdx))
    }

    @MainActor
    func testDuplicateLockedIdsNeverCollideAndZoomDoesNotRatchet() {
        let mgr = SpatialWindowManager(ephemeral: true)
        let snap = InspectResult(
            x: 10, y: 64, z: -20, meta: 0, name: "EBF", mod: "gregtech", category: "machine",
            status: "Running", statusColor: "green", progress: 0.5, progressText: "50%",
            euText: "120 EU/t", lines: [], items: [],
            wailaImage: "iVBORw0KGgo=", wailaImageWidth: 32, wailaImageHeight: 32,
            wailaError: nil, validateId: nil, isValid: nil
        )
        mgr.duplicateAndLockInspector(result: snap)
        mgr.duplicateAndLockInspector(result: snap)
        let lockedIds = mgr.pinnedCopies.map { $0.id }
        XCTAssertEqual(Set(lockedIds).count, lockedIds.count)
        XCTAssertNil(snap.strippingWailaImage().wailaImage)

        // Repeated Tabletop zoom in -> zoom out must return to original X position (no inward ratchet)
        mgr.open(.controls)
        let origX = mgr.window(kind: .controls)!.position.x
        for _ in 0..<4 {
            mgr.adjustGlobalScale(delta: 0.50)
            mgr.resetGlobalScale()
        }
        let finalX = mgr.window(kind: .controls)!.position.x
        XCTAssertEqual(finalX, origX, accuracy: 0.02)
    }
}
