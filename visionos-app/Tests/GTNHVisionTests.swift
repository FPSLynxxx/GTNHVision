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

    // MARK: - 7. Virtual-Monitor Companion, Cylindrical Orbit, Snap Ghost, Auto-Tidy, Live Pinned WAILA & Perf Regressions

    func testPlayerBeaconExtendedCrosshairDecodeAndLegacyBackcompat() {
        func appendI32(_ d: inout Data, _ v: Int32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
        func appendF32(_ d: inout Data, _ v: Float) { var le = v.bitPattern.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }

        // 1. Legacy 20-byte payload (no crosshair bytes) -> lookBlock must be nil
        var legacy = Data()
        appendI32(&legacy, 0)
        appendF32(&legacy, -100.5); appendF32(&legacy, 64.0); appendF32(&legacy, 200.25); appendF32(&legacy, 90.0)
        guard let pktLegacy = WireDecoder.decodePlayerBeacon(legacy) else {
            return XCTFail("Failed to decode legacy 20-byte beacon")
        }
        XCTAssertEqual(pktLegacy.dim, 0)
        XCTAssertEqual(pktLegacy.x, -100.5, accuracy: 0.001)
        XCTAssertNil(pktLegacy.lookBlock)

        // 2. Extended 33-byte payload with hasLook = 1 -> decodes exact lookBlock
        var ext = legacy
        ext.append(1)
        appendI32(&ext, -240); appendI32(&ext, 65); appendI32(&ext, 132)
        guard let pktExt = WireDecoder.decodePlayerBeacon(ext) else {
            return XCTFail("Failed to decode extended 33-byte beacon")
        }
        XCTAssertEqual(pktExt.lookBlock, SIMD3<Int32>(-240, 65, 132))

        // 3. Extended 33-byte payload with hasLook = 0 -> lookBlock must be nil
        var extNone = legacy
        extNone.append(0)
        appendI32(&extNone, 10); appendI32(&extNone, 20); appendI32(&extNone, 30)
        XCTAssertNil(WireDecoder.decodePlayerBeacon(extNone)?.lookBlock)
    }

    func testValidateRequestEncodesLiveRefreshFlagCleanly() throws {
        guard let normalFrame = WireDecoder.encodeValidateRequest(
            validateId: "locked-1", x: 1, y: 64, z: 2, expectedName: "EBF", liveRefresh: false
        ), let (_, normalPayload) = WireDecoder.decodeHeader(normalFrame) else {
            return XCTFail("Failed to encode normal validate request")
        }
        let normalObj = try JSONSerialization.jsonObject(with: normalPayload) as? [String: Any]
        XCTAssertEqual(normalObj?["validateId"] as? String, "locked-1")
        XCTAssertNil(normalObj?["liveRefresh"])

        guard let liveFrame = WireDecoder.encodeValidateRequest(
            validateId: "locked-1", x: 1, y: 64, z: 2, expectedName: "EBF", liveRefresh: true
        ), let (_, livePayload) = WireDecoder.decodeHeader(liveFrame) else {
            return XCTFail("Failed to encode liveRefresh validate request")
        }
        let liveObj = try JSONSerialization.jsonObject(with: livePayload) as? [String: Any]
        XCTAssertEqual(liveObj?["liveRefresh"] as? Bool, true)
    }

    @MainActor
    func testCylindricalOrbitProjectAndUnprojectRoundTripWithoutDoubleZDrift() {
        let samples: [SIMD3<Float>] = [
            SIMD3<Float>(0.0, 0.0, 0.0),
            SIMD3<Float>(1.15, 0.12, 0.0),    // ~43° right (past old 39° clamp wall!)
            SIMD3<Float>(-1.75, -0.18, 0.15), // ~66° left, slightly closer
            SIMD3<Float>(1.85, 0.25, -0.20)   // ~70° right, slightly farther
        ]
        for orig in samples {
            let (worldPos, _) = SpatialWindowRig.projectToCockpit(orig)
            let back = SpatialWindowRig.unprojectFromCockpit(worldPos)
            XCTAssertEqual(back.x, orig.x, accuracy: 0.004)
            XCTAssertEqual(back.y, orig.y, accuracy: 0.002)
            XCTAssertEqual(back.z, orig.z, accuracy: 0.004)
        }
        // Orbiting past ±0.68 rad (1.03m) must keep increasing worldX rather than clamping flat
        let (p45, _) = SpatialWindowRig.projectToCockpit(SIMD3<Float>(1.19, 0, 0))
        let (p70, _) = SpatialWindowRig.projectToCockpit(SIMD3<Float>(1.85, 0, 0))
        XCTAssertGreaterThan(p70.x, p45.x + 0.25)
    }

    @MainActor
    func testSnapGhostOutlineDimensionsAndNonClippingSideSnap() {
        let mgr = SpatialWindowManager(ephemeral: true)
        mgr.setActiveMode(.immersive)
        mgr.open(.inspector)
        mgr.open(.alerts)
        guard let iIdx = mgr.windows.firstIndex(where: { $0.kind == .inspector }),
              let aIdx = mgr.windows.firstIndex(where: { $0.kind == .alerts }) else {
            return XCTFail("Missing inspector/alerts windows")
        }
        let insId = mgr.windows[iIdx].id
        let altId = mgr.windows[aIdx].id
        mgr.windows[iIdx].position = SIMD3<Float>(0.20, 0.0, 0.0)
        mgr.windows[aIdx].position = SIMD3<Float>(0.90, 0.0, 0.0)

        let startWorld = SpatialWindowRig.projectToCockpit(mgr.windows[aIdx].position).0
        let desiredSnapArcX = mgr.windows[iIdx].position.x
            + mgr.effectiveHalfWidthMeters(for: mgr.windows[iIdx])
            + mgr.effectiveHalfWidthMeters(for: mgr.windows[aIdx]) + 0.04
        let targetWorld = SpatialWindowRig.projectToCockpit(SIMD3<Float>(desiredSnapArcX, 0.0, 0.0)).0

        mgr.beginDrag(id: altId)
        mgr.updateDrag(id: altId, deltaWorkspace: targetWorld - startWorld)
        guard let snap = mgr.liveSnapPreview else {
            return XCTFail("Expected live snap preview when dragging next to Inspector")
        }
        XCTAssertEqual(snap.targetId, insId)
        XCTAssertEqual(snap.kind, .edge(.right))
        XCTAssertGreaterThan(snap.ghostSize.x, 0.15)
        XCTAssertGreaterThan(snap.ghostSize.y, 0.15)

        mgr.endDrag(id: altId)
        let ins = mgr.window(id: insId)!
        let alt = mgr.window(id: altId)!
        // Verify 3D right edge of Inspector and left edge of Alerts do NOT clip on the curved cylinder
        let (pIns, rIns) = SpatialWindowRig.projectToCockpit(ins.position)
        let (pAlt, rAlt) = SpatialWindowRig.projectToCockpit(alt.position)
        let insRightEdge = pIns + rIns.act(SIMD3<Float>(mgr.effectiveHalfWidthMeters(for: ins), 0, 0))
        let altLeftEdge = pAlt + rAlt.act(SIMD3<Float>(-mgr.effectiveHalfWidthMeters(for: alt), 0, 0))
        XCTAssertGreaterThan(simd_distance(insRightEdge, altLeftEdge), 0.020)
    }

    @MainActor
    func testAutoTidyArcArrangesSingleAndMultiRowWithoutOverlap() {
        let mgr = SpatialWindowManager(ephemeral: true)
        mgr.setActiveMode(.immersive)
        mgr.open(.controls)
        mgr.open(.inspector)
        mgr.open(.alerts)
        // Stack them directly on top of each other first
        for i in mgr.windows.indices where mgr.windows[i].isOpen {
            mgr.windows[i].position = .zero
        }
        mgr.autoTidyVisibleWindows()
        let open3 = mgr.visibleWindows.filter { $0.pinMode == .floating }
        XCTAssertEqual(open3.count, 3)
        for i in 0..<open3.count {
            for j in (i + 1)..<open3.count {
                let a = open3[i], b = open3[j]
                let minSep = mgr.effectiveHalfWidthMeters(for: a) + mgr.effectiveHalfWidthMeters(for: b)
                XCTAssertGreaterThan(abs(a.position.x - b.position.x), minSep)
            }
        }

        // Now open 5+ windows -> must form balanced 2-row grid with zero overlap
        mgr.open(.dashboards)
        mgr.open(.environment)
        mgr.autoTidyVisibleWindows()
        let open5 = mgr.visibleWindows.filter { $0.pinMode == .floating }
        let distinctYs = Set(open5.map { Int(round($0.position.y * 100)) })
        XCTAssertEqual(distinctYs.count, 2)
    }

    @MainActor
    func testSeparateTabletopAndImmersiveLayoutsForMenusGuisPinsScaleAndAnchors() {
        let mgr = SpatialWindowManager(ephemeral: true)
        let snap = InspectResult(
            x: 5, y: 64, z: 5, meta: 0, name: "LCR", mod: "gregtech", category: "machine",
            status: "Active", statusColor: "green", progress: 0.25, progressText: "25%",
            euText: "480 EU/t", lines: [], items: [],
            wailaImage: "iVBORw0KGgo=", wailaImageWidth: 32, wailaImageHeight: 32,
            wailaError: nil, validateId: nil, isValid: nil
        )
        let spec = CustomDashboardSpec(id: "sep-gui-1", title: "Reactor", icon: "bolt.fill", widgets: [])
        mgr.setActiveMode(.tabletop)
        mgr.open(.controls)
        mgr.popOutDashboard(spec)
        mgr.duplicateAndLockInspector(result: snap)
        let popId = mgr.poppedDashboardWindowId(for: spec.id)
        let lockId = mgr.pinnedCopies.first!.id

        let ttCtrlPos = SIMD3<Float>(-0.45, 0.12, 0.0)
        let ttPopPos = SIMD3<Float>(0.35, 0.18, 0.0)
        let ttLockPos = SIMD3<Float>(0.42, -0.18, 0.0)
        mgr.windows[mgr.windows.firstIndex { $0.id == SpatialWindowKind.controls.rawValue }!].position = ttCtrlPos
        mgr.windows[mgr.windows.firstIndex { $0.id == popId }!].position = ttPopPos
        mgr.windows[mgr.windows.firstIndex { $0.id == lockId }!].position = ttLockPos
        mgr.adjustGlobalScale(delta: -0.15) // 0.85x in Tabletop
        mgr.setWorkspaceAnchor(SIMD3<Float>(0.10, 0.05, 0.30), for: .tabletop)

        // Switch to Immersive and place everything differently
        mgr.setActiveMode(.immersive)
        mgr.windows[mgr.windows.firstIndex { $0.id == SpatialWindowKind.controls.rawValue }!].position = SIMD3<Float>(-0.88, -0.10, 0.0)
        mgr.windows[mgr.windows.firstIndex { $0.id == popId }!].position = SIMD3<Float>(0.80, 0.30, 0.0)
        mgr.windows[mgr.windows.firstIndex { $0.id == lockId }!].position = SIMD3<Float>(-0.20, 0.40, 0.0)
        mgr.adjustGlobalScale(delta: 0.25) // 1.25x in Immersive
        mgr.setWorkspaceAnchor(SIMD3<Float>(-0.20, 0.10, 1.70), for: .immersive)

        // Return to Tabletop -> every menu, popped GUI, locked pin, scale, and anchor must be untouched!
        mgr.setActiveMode(.tabletop)
        XCTAssertEqual(mgr.globalUIScale, 0.85, accuracy: 0.01)
        XCTAssertEqual(mgr.workspaceAnchor(for: .tabletop).x, 0.10, accuracy: 0.001)
        XCTAssertEqual(mgr.workspaceAnchor(for: .immersive).z, 1.70, accuracy: 0.001)
        XCTAssertEqual(mgr.window(kind: .controls)!.position.x, ttCtrlPos.x, accuracy: 0.02)
        XCTAssertEqual(mgr.window(id: popId)!.position.x, ttPopPos.x, accuracy: 0.02)
        XCTAssertEqual(mgr.window(id: lockId)!.position.x, ttLockPos.x, accuracy: 0.02)
    }

    @MainActor
    func testLivePinnedWailaToggleAndValidationImageHydration() {
        let mgr = SpatialWindowManager(ephemeral: true)
        let strippedSnap = InspectResult(
            x: 12, y: 70, z: -30, meta: 0, name: "EBF", mod: "gregtech", category: "machine",
            status: "Idle", statusColor: "cyan", progress: 0, progressText: "",
            euText: "", lines: [], items: [],
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: nil, validateId: nil, isValid: nil
        )
        mgr.duplicateAndLockInspector(result: strippedSnap)
        let lockId = mgr.pinnedCopies.first!.id
        XCTAssertTrue(mgr.window(id: lockId)?.isLiveRefreshEnabled ?? false)

        mgr.toggleLiveRefresh(id: lockId)
        XCTAssertFalse(mgr.window(id: lockId)?.isLiveRefreshEnabled ?? true)

        // Apply fresh live validation response with PNG -> must hydrate image & clear validationError
        let liveResp = InspectResult(
            x: 12, y: 70, z: -30, meta: 0, name: "Electric Blast Furnace", mod: "gregtech", category: "validate",
            status: "Valid", statusColor: "green", progress: -1, progressText: "",
            euText: "", lines: [], items: [],
            wailaImage: "iVBORw0KGgoAAAANSUhEUg==", wailaImageWidth: 240, wailaImageHeight: 96,
            wailaError: nil, validateId: lockId, isValid: true
        )
        mgr.applyValidationResult(liveResp)
        XCTAssertNil(mgr.window(id: lockId)?.validationError)
        XCTAssertEqual(mgr.window(id: lockId)?.pinnedInspectSnapshot?.wailaImage, "iVBORw0KGgoAAAANSUhEUg==")
        XCTAssertEqual(mgr.window(id: lockId)?.pinnedInspectSnapshot?.wailaImageWidth, 240)
    }

    @MainActor
    func testTabletopPreOriginBeaconNeverPushesWorldOutsideVolume() {
        let sm = SceneManager()
        sm.resetWorldOriginLock()
        // Beacon arrives BEFORE telemetry locks worldOrigin -> must stay at clean default center!
        sm.updatePlayerBeacon(x: -1420, y: 68, z: 850, yawDeg: 45, lookBlock: nil)
        XCTAssertEqual(sm.dioramaOffset.x, SceneManager.defaultTabletopWorldOffset.x, accuracy: 0.001)
        XCTAssertEqual(sm.dioramaOffset.z, SceneManager.defaultTabletopWorldOffset.z, accuracy: 0.001)

        // Once worldOrigin locks, Tabletop centers cleanly inside the close-low ergonomic table zone
        sm.setWorldOrigin(SIMD3<Float>(-1420, 68, 850))
        XCTAssertLessThanOrEqual(abs(sm.dioramaOffset.x), 0.72)
        XCTAssertGreaterThanOrEqual(sm.dioramaOffset.y, -0.58)
        XCTAssertLessThanOrEqual(sm.dioramaOffset.y, 0.36)
        XCTAssertGreaterThanOrEqual(sm.dioramaOffset.z, -0.45)
        XCTAssertLessThanOrEqual(sm.dioramaOffset.z, 0.76)

        // Tabletop spawns close & low (+Z, -Y) while UI workspace spawns cleanly BEHIND (-Z) and ABOVE (+Y) it
        let ttWorld = SceneManager.defaultTabletopWorldOffset
        let ttUi = SpatialWindowManager.defaultTabletopWorkspaceAnchor
        XCTAssertLessThanOrEqual(ttWorld.y, -0.30)
        XCTAssertGreaterThanOrEqual(ttWorld.z, 0.30)
        XCTAssertGreaterThan(ttUi.y, ttWorld.y + 0.40)
        XCTAssertLessThan(ttUi.z, ttWorld.z - 0.40)
    }

    @MainActor
    func testBridgeAutoReconnectDefaultsAndManualDisconnectCancelsRetry() {
        let client = BridgeClient()
        XCTAssertTrue(client.autoReconnectEnabled)
        XCTAssertFalse(client.isReconnecting)
        client.disconnect()
        XCTAssertFalse(client.isConnected)
        XCTAssertFalse(client.isReconnecting)
        XCTAssertEqual(client.statusText, "Disconnected")
    }

    @MainActor
    func testHighestSeverityAlertPrioritizesFaultOverMaintenance() {
        let sm = SceneManager()
        XCTAssertNil(sm.highestSeverityAlert)

        let maint = AlertBeacon(x: 10, y: 64, z: 20, severity: "maintenance", kind: "maintenance", label: "Boiler", detail: "Needs Wrench")
        let fault = AlertBeacon(x: -50, y: 70, z: 120, severity: "fault", kind: "powerfail", label: "EBF", detail: "Power Fail")
        sm.updateAlertBeacons([maint, fault])

        XCTAssertEqual(sm.highestSeverityAlert?.label, "EBF")
        XCTAssertEqual(sm.highestSeverityAlert?.severity, "fault")

        sm.updateAlertBeacons([maint])
        XCTAssertEqual(sm.highestSeverityAlert?.label, "Boiler")
    }

    @MainActor
    func testImmersiveDefaultsToSkyboxAndDhLodDecodeRoundTrip() {
        let sm = SceneManager()
        XCTAssertFalse(sm.usePassthrough, "1:1 Immersive must default to Skybox (not Passthrough) so Companion stays topmost")
        XCTAssertTrue(sm.dhLodEnabled)

        // Build a golden 0x03 DH_LOD_TILE_MESH payload (dim=0, tier=2, rx=-4, rz=7, 3 verts, 3 indices)
        var payload = Data()
        func appendInt32(_ v: Int32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) } }
        func appendUInt32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) } }
        func appendFloat(_ v: Float) { appendUInt32(v.bitPattern) }

        appendInt32(0)
        payload.append(2) // tier 2 = 128x128 blocks
        appendInt32(-4)
        appendInt32(7)
        appendUInt32(3)
        appendUInt32(3)
        let verts: [(Float, Float, Float, UInt32)] = [
            (0, 64, 0, 0xFF48A36A),
            (0, 64, 128, 0xFF48A36A),
            (128, 64, 128, 0xFF48A36A)
        ]
        for (x, y, z, rgba) in verts {
            appendFloat(x); appendFloat(y); appendFloat(z)
            appendFloat(0); appendFloat(1); appendFloat(0)
            appendUInt32(rgba)
        }
        appendUInt32(0); appendUInt32(1); appendUInt32(2)

        let decoded = WireDecoder.decodeDhLodTileMesh(payload)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.key.dim, 0)
        XCTAssertEqual(decoded?.key.tier, 2)
        XCTAssertEqual(decoded?.key.tileBlocks, 128)
        XCTAssertEqual(decoded?.key.rx, -4)
        XCTAssertEqual(decoded?.key.rz, 7)
        XCTAssertEqual(decoded?.positions.count, 3)
        XCTAssertEqual(decoded?.indices, [0, 1, 2])
        XCTAssertEqual(decoded?.rawColors.first, 0xFF48A36A)

        // Malformed out-of-bounds index must be rejected cleanly
        var bad = payload
        bad.replaceSubrange((bad.count - 4)..<bad.count, with: [99, 0, 0, 0])
        XCTAssertNil(WireDecoder.decodeDhLodTileMesh(bad))
    }
}
