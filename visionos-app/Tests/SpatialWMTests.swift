import XCTest
import simd
@testable import GTNHVision

@MainActor
final class SpatialWMTests: XCTestCase {

    private func makeSampleInspect(x: Int = 10, y: Int = 64, z: Int = -20, name: String = "Electric Blast Furnace") -> InspectResult {
        InspectResult(
            x: x, y: y, z: z, meta: 0,
            name: name, mod: "GregTech", category: "Machine",
            status: "Active", statusColor: "#22C55E",
            progress: 0.45, progressText: "45%", euText: "512 EU/t",
            lines: ["Coil: Kanthal", "Temp: 2700K"], items: [],
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: nil, validateId: nil, isValid: true
        )
    }

    func testLifecyclePopOutRenameDuplicateUndoRedoAndZFocus() {
        let store = WMStore(ephemeral: true)

        // Open, toggle, minimize, restore
        let waila = store.open(.waila)
        XCTAssertTrue(waila.isOpen)
        XCTAssertFalse(waila.isMinimized)

        store.minimize(id: waila.id)
        XCTAssertTrue(store.window(id: waila.id)?.isMinimized == true)
        XCTAssertFalse(store.visibleWindows.contains { $0.id == waila.id })

        store.restore(id: waila.id)
        XCTAssertFalse(store.window(id: waila.id)?.isMinimized == true)

        // Custom naming + undo/redo
        store.renameWindow(id: waila.id, name: "EBF Monitor")
        XCTAssertEqual(store.window(id: waila.id)?.displayTitle, "EBF Monitor")
        XCTAssertTrue(store.canUndo)
        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.window(id: waila.id)?.displayTitle, "WAILA Inspector")
        XCTAssertTrue(store.redo())
        XCTAssertEqual(store.window(id: waila.id)?.displayTitle, "EBF Monitor")

        // Unlimited pop-out windows & general duplication (tabletop is open by default + waila + pop1 + pop2 + dup = 5)
        let pop1 = store.popOut(kind: .alerts, title: "Alert Feed A")
        let pop2 = store.popOut(kind: .alerts, title: "Alert Feed B")
        XCTAssertNotEqual(pop1.id, pop2.id)
        let dup = store.duplicateWindow(id: pop1.id)
        XCTAssertNotNil(dup)
        XCTAssertEqual(store.openWindows.count, 5)

        // Z-order focusing
        store.focus(id: waila.id)
        let maxZ = store.windows.map(\.zOrder).max() ?? 0
        XCTAssertEqual(store.window(id: waila.id)?.zOrder, maxZ)

        // Hide all / Show all
        store.hideAll()
        XCTAssertTrue(store.visibleWindows.isEmpty)
        store.showAll()
        XCTAssertEqual(store.visibleWindows.count, 5)
    }

    func testDuplicateAndLockWailaLiveAutoUpdatesAndPngCache() {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wm_png_\(UUID().uuidString)", isDirectory: true)
        let cache = WMImageCache(directory: tmpDir)
        let store = WMStore(ephemeral: true, imageCache: cache)

        // Valid 1x1 transparent PNG in base64
        let tinyPngB64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
        let img = cache.storeBase64Sync(tinyPngB64, forKey: "test_key")
        XCTAssertNotNil(img)
        XCTAssertNotNil(cache.image(forKey: "test_key"))

        let locked = store.duplicateAndLockWaila(result: makeSampleInspect())
        XCTAssertTrue(locked.payload.isLockedWaila)
        XCTAssertTrue(locked.payload.isLiveAutoUpdateEnabled)

        // Live auto-update mutates matching locked card
        let updated = makeSampleInspect(name: "EBF Mk2")
        store.applyLiveWailaUpdate(updated)
        XCTAssertEqual(store.window(id: locked.id)?.title, "EBF Mk2")

        // Freeze stops live updates
        store.toggleLiveAutoUpdate(id: locked.id)
        XCTAssertFalse(store.window(id: locked.id)?.payload.isLiveAutoUpdateEnabled == true)
        store.applyLiveWailaUpdate(makeSampleInspect(name: "Should Ignore"))
        XCTAssertEqual(store.window(id: locked.id)?.title, "EBF Mk2")

        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testMagneticSnapAdjustmentAvoidOverlapWhileDockedAndSubtreeMove() {
        let store = WMStore(ephemeral: true)
        store.close(.tabletop)
        let root = store.popOut(kind: .waila, title: "Root", near: SIMD3<Float>(0, 0.10, 0))
        let child = store.popOut(kind: .alerts, title: "Child", near: SIMD3<Float>(0.80, 0.10, 0))

        // Standalone cards NEVER get Master status before anything is snapped to them!
        XCTAssertFalse(store.isDockMaster(id: root.id))
        XCTAssertFalse(store.isDockMaster(id: child.id))
        XCTAssertNil(store.dockMasterWindow(for: root.id))
        XCTAssertNil(store.dockMasterWindow(for: child.id))

        // Drag child close to root's right edge so magnetic snap triggers
        let rootW = root.widthMeters()
        let childW = child.widthMeters()
        let targetX = WMLayoutEngine.horizontalArcSpacing(halfW1: rootW * 0.5, halfW2: childW * 0.5, radialOffset: 0)
        store.beginDrag(id: child.id)
        store.updateDrag(id: child.id, deltaWorkspace: SIMD3<Float>(targetX - child.position.x, 0, 0))
        XCTAssertNotNil(store.liveSnapPreview)
        store.endDrag(id: child.id)

        XCTAssertEqual(store.window(id: child.id)?.dock?.parentId, root.id)
        XCTAssertEqual(store.window(id: child.id)?.dock?.edge, .right)

        // Post-snap magnetic slide adjustment along the docked edge
        let beforeY = store.window(id: child.id)?.position.y ?? 0
        store.adjustDockedSlide(id: child.id, delta: 0.08)
        let afterY = store.window(id: child.id)?.position.y ?? 0
        XCTAssertGreaterThan(afterY, beforeY + 0.05)

        // Dock a second child onto the same right edge -> overlap avoidance MUST shift it clear!
        let child2 = store.popOut(kind: .environment, title: "Child 2", near: SIMD3<Float>(0.90, 0.10, 0))
        let targetX2 = WMLayoutEngine.horizontalArcSpacing(halfW1: rootW * 0.5, halfW2: child2.widthMeters() * 0.5, radialOffset: 0)
        store.beginDrag(id: child2.id)
        store.updateDrag(id: child2.id, deltaWorkspace: SIMD3<Float>(targetX2 - child2.position.x, afterY - child2.position.y, 0))
        store.endDrag(id: child2.id)

        if let c1 = store.window(id: child.id), let c2 = store.window(id: child2.id) {
            let box1 = WMLayoutEngine.PanelBox(id: c1.id, center: c1.position, halfW: c1.widthMeters() * 0.5, halfH: c1.heightMeters() * 0.5)
            let box2 = WMLayoutEngine.PanelBox(id: c2.id, center: c2.position, halfW: c2.widthMeters() * 0.5, halfH: c2.heightMeters() * 0.5)
            XCTAssertFalse(WMLayoutEngine.boxesOverlap(box1, box2, marginX: 0.0, marginY: 0.0))
        }

        // Dock Master queries identify the root driver and count its docked subtree cleanly
        XCTAssertTrue(store.isDockMaster(id: root.id))
        XCTAssertFalse(store.isDockMaster(id: child.id))
        XCTAssertGreaterThanOrEqual(store.dockedDescendantCount(for: root.id), 1)
        XCTAssertEqual(store.dockMasterWindow(for: child.id)?.id, root.id)
        XCTAssertEqual(store.dockMasterWindow(for: root.id)?.id, root.id)

        // Moving root moves docked subtree together!
        let oldChildX = store.window(id: child.id)?.position.x ?? 0
        store.beginDrag(id: root.id)
        store.updateDrag(id: root.id, deltaWorkspace: SIMD3<Float>(-0.20, 0.05, 0))
        store.endDrag(id: root.id)
        let newChildX = store.window(id: child.id)?.position.x ?? 0
        XCTAssertLessThan(newChildX, oldChildX - 0.10)

        // Pulling the last remaining snapped child past breakaway mid-drag immediately clears Master status on root!
        store.undock(id: child2.id)
        XCTAssertEqual(store.window(id: child.id)?.dock?.parentId, root.id)
        XCTAssertTrue(store.isDockMaster(id: root.id))
        store.beginDrag(id: child.id)
        store.updateDrag(id: child.id, deltaWorkspace: SIMD3<Float>(0.18, 0, 0))
        XCTAssertEqual(store.activeBreakawayChildId, child.id)
        XCTAssertFalse(store.isDockMaster(id: root.id), "Master status must clear the instant the last child breaks away mid-drag")
        store.endDrag(id: child.id)
        XCTAssertFalse(store.isDockMaster(id: root.id))
        XCTAssertNil(store.dockMasterWindow(for: root.id))
    }

    func testLockGroupMoveResizeUIScaleAutoTidyPresetsAndPersistence() {
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("wm_persist_\(UUID().uuidString).json")
        let persistence = WMPersistence(fileURL: tmpFile)
        let store = WMStore(ephemeral: false, persistence: persistence)
        // Clear the central Tabletop stage so Panel A (-0.40) dragging +0.15 doesn't collide with it and bounce the lock group back.
        store.close(.tabletop)

        let a = store.popOut(kind: .waila, title: "Panel A", near: SIMD3<Float>(-0.40, 0.10, 0))
        let b = store.popOut(kind: .environment, title: "Panel B", near: SIMD3<Float>(0.40, 0.10, 0))
        store.lockWindowsTogether([a.id, b.id])

        // Moving A moves locked-group partner B together
        let oldBX = store.window(id: b.id)?.position.x ?? 0
        store.beginDrag(id: a.id)
        store.updateDrag(id: a.id, deltaWorkspace: SIMD3<Float>(0.15, 0, 0))
        store.endDrag(id: a.id)
        let newBX = store.window(id: b.id)?.position.x ?? 0
        XCTAssertGreaterThan(newBX, oldBX + 0.10)

        // Independent W × H 3D corner resize (GPU stretch mid-drag -> single baseWidthPt × baseHeightPt commit on release!) & global UI scale
        let origW = store.window(id: a.id)?.baseWidthPt ?? 0
        let origH = store.window(id: a.id)?.baseHeightPt ?? 0
        store.beginResize(id: a.id, corner: .bottomRight)
        store.updateResize(id: a.id, deltaWorkspace: SIMD3<Float>(0.12, 0, 0))
        // Mid-drag: SwiftUI baseWidthPt is untouched (zero mid-drag backing texture reallocation!), while GPU liveScaleXY.x > 1.15
        XCTAssertEqual(store.window(id: a.id)?.baseWidthPt ?? 0, origW, accuracy: 0.01)
        XCTAssertGreaterThan(store.liveScaleXY[a.id]?.x ?? 1.0, 1.15)
        XCTAssertEqual(store.liveScaleXY[a.id]?.y ?? 1.0, 1.0, accuracy: 0.01)
        store.endResize(id: a.id)
        XCTAssertGreaterThan(store.window(id: a.id)?.baseWidthPt ?? 0, origW + 100.0)
        XCTAssertEqual(store.window(id: a.id)?.baseHeightPt ?? 0, origH, accuracy: 0.5)

        store.setGlobalUIScale(1.25)
        XCTAssertEqual(store.globalUIScale, 1.25, accuracy: 0.001)

        // Auto-tidy arc & stack
        store.autoTidy(style: .curvedArc)
        store.autoTidy(style: .verticalStack)

        // Preset save, rename, load
        let preset = store.savePreset(named: "Factory Ops")
        store.renamePreset(id: preset.id, to: "Power Room")
        XCTAssertEqual(store.presets.first(where: { $0.id == preset.id })?.name, "Power Room")

        // Persistence across sessions
        let reloaded = WMStore(ephemeral: false, persistence: persistence)
        XCTAssertEqual(reloaded.globalUIScale, 1.25, accuracy: 0.001)
        XCTAssertEqual(reloaded.presets.first?.name, "Power Room")
        XCTAssertNotNil(reloaded.window(id: a.id))

        persistence.deleteStore()
    }

    func testAutoTidyRespectsAppleVisionOSComfortableFieldOfView() {
        let store = WMStore(ephemeral: true)
        // Spawn 5 wide windows so a single row would exceed Apple HIG's comfortable ±38° primary FoV
        for i in 1...5 {
            _ = store.popOut(kind: .waila, title: "Panel \(i)")
        }
        store.autoTidy(style: .curvedArc)

        // Two-row wrap must keep horizontal arc tightly inside comfortable FoV and use multiple Y levels
        let ys = Set(store.visibleWindows.map { Int(round($0.position.y * 100)) })
        XCTAssertGreaterThanOrEqual(ys.count, 2, "Auto-Tidy Arc should wrap to 2 rows rather than pushing panels behind the user's neck")
        let maxArc = WMLayoutEngine.orbitRadiusMeters * WMLayoutEngine.comfortableFovHalfAngleRad + 0.35
        for w in store.visibleWindows {
            XCTAssertLessThanOrEqual(abs(w.position.x), maxArc)
        }
    }

    func testResizingWindowPreservesFullChromeHandleClearanceWithNeighbors() {
        let store = WMStore(ephemeral: true)
        let left = store.popOut(kind: .waila, title: "Left", near: SIMD3<Float>(-0.24, 0.08, 0))
        let right = store.popOut(kind: .alerts, title: "Right", near: SIMD3<Float>(0.24, 0.08, 0))

        // Resize Left dramatically larger toward Right
        store.beginResize(id: left.id, corner: .bottomRight)
        store.updateResize(id: left.id, deltaWorkspace: SIMD3<Float>(0.28, -0.24, 0))
        store.endResize(id: left.id)

        guard let l = store.window(id: left.id), let r = store.window(id: right.id) else {
            return XCTFail("Missing windows after resize")
        }
        let lHalf = l.halfSizeMeters(globalScale: store.globalUIScale)
        let rHalf = r.halfSizeMeters(globalScale: store.globalUIScale)
        let gapX = abs(l.position.x - r.position.x) - (lHalf.x + rHalf.x)
        let gapY = abs(l.position.y - r.position.y) - (lHalf.y + rHalf.y)
        // Must clear chrome handles on at least one axis (>= separationGapX or separationGapY)
        XCTAssertTrue(
            gapX >= WMLayoutEngine.separationGapXMeters - 0.005 || gapY >= WMLayoutEngine.separationGapYMeters - 0.005,
            "Expected chrome-safe clearance after resize, got gapX=\(gapX), gapY=\(gapY)"
        )
    }

    func testSuggestions2Through7HeightMatchToastGroupQuickConfigFovAndPositionLock() {
        let store = WMStore(ephemeral: true)
        let a = store.popOut(kind: .waila, title: "Power A", near: SIMD3<Float>(-0.20, 0.08, 0))
        let b = store.popOut(kind: .alerts, title: "Power B", near: SIMD3<Float>(0.25, 0.08, 0))

        // #4 Lock group with color swatch & quick config (rename, color, pin, hide, ungroup)
        guard let grp = store.lockWindowsTogether([a.id, b.id], name: "Power Wall", color: .mint) else {
            return XCTFail("Expected lock group creation")
        }
        XCTAssertEqual(grp.name, "Power Wall")
        XCTAssertEqual(grp.color, .mint)
        store.renameLockGroup(id: grp.id, to: "Main Bus")
        store.setLockGroupColor(id: grp.id, color: .lavender)
        XCTAssertEqual(store.lockGroup(for: grp.id)?.name, "Main Bus")
        XCTAssertEqual(store.lockGroup(for: grp.id)?.color, .lavender)

        // #7 Position Lock prevents drag/resize & keeps window immovable
        store.togglePositionLocked(id: a.id)
        XCTAssertTrue(store.window(id: a.id)?.isPositionLocked == true)
        let lockedPosBefore = store.window(id: a.id)?.position
        store.beginDrag(id: a.id)
        store.updateDrag(id: a.id, deltaWorkspace: SIMD3<Float>(0.50, 0.20, 0))
        store.endDrag(id: a.id)
        XCTAssertEqual(store.window(id: a.id)?.position, lockedPosBefore)

        // #3 Soft-delete toast emitted when closing pop-out
        store.close(id: b.id)
        XCTAssertNotNil(store.recentToast)
        XCTAssertTrue(store.recentToast?.canUndo == true)

        // Sync UI's copies Tabletop layout/scale/windows into 1:1 Immersive while preserving 1:1 anchor
        store.setGlobalUIScale(1.20)
        let immAnchorBefore = store.workspaceAnchor(for: .immersive)
        store.syncUIsAcrossModes()
        store.setActiveMode(.immersive)
        XCTAssertEqual(store.globalUIScale, 1.20, accuracy: 0.001)
        XCTAssertNotNil(store.window(id: a.id))
        XCTAssertEqual(store.workspaceAnchor(for: .immersive), immAnchorBefore)
    }

    func testWave1And2MixMatchMultiBlockTotalsDrawerSlotsAndThresholdAlarms() {
        let dashStore = CustomDashboardStore(ephemeral: true)
        let dash = dashStore.createBlankDashboard(title: "Petrochem & Power")

        let hvBuf = BoundBlockRef(x: 130, y: 64, z: -38, blockName: "HV Battery Buffer")
        let lsc = BoundBlockRef(x: 136, y: 64, z: -38, blockName: "LSC")
        let oilTank = BoundBlockRef(x: 118, y: 64, z: -40, blockName: "Crude Oil Tank")
        let fuelTank = BoundBlockRef(x: 122, y: 64, z: -40, blockName: "Diesel Fuel Tank")
        let berryDrawer = BoundBlockRef(x: 114, y: 65, z: -36, blockName: "Oil Berry Drawer", slot: 0)

        let totalPowerWidget = DashboardWidget(
            kind: .progressBar,
            label: "Total System Power",
            accent: .cyan,
            source: .multiBlockAggregate(blocks: [hvBuf, lsc], field: .energyCharge, op: .sum)
        )
        let fuelWidget = DashboardWidget(
            kind: .progressBar,
            label: "Diesel Fuel Tank",
            accent: .amber,
            source: .multiBlockAggregate(blocks: [fuelTank], field: .fluidLevel, op: .sum),
            threshold: DashboardThresholdRule(comparator: .below, thresholdPercent: 25.0, severity: .warn, spawn3DBeacon: true)
        )
        let berryWidget = DashboardWidget(
            kind: .metricText,
            label: "Oil Berries",
            accent: .purple,
            source: .multiBlockAggregate(blocks: [berryDrawer], field: .storageCount, op: .sum)
        )
        let chainWidget = DashboardWidget(
            kind: .productionChain,
            label: "Oil Chain",
            accent: .cyan,
            source: .productionChain(stages: [
                ChainStageBinding(label: "Oil Berries", blocks: [berryDrawer], field: .storageCount, accent: .purple),
                ChainStageBinding(label: "Crude Oil", blocks: [oilTank], field: .fluidLevel, accent: .amber),
                ChainStageBinding(label: "Diesel", blocks: [fuelTank], field: .fluidLevel, accent: .amber),
                ChainStageBinding(label: "Power", blocks: [hvBuf, lsc], field: .energyCharge, accent: .cyan)
            ])
        )
        dashStore.addWidget(to: dash.id, widget: totalPowerWidget)
        dashStore.addWidget(to: dash.id, widget: fuelWidget)
        dashStore.addWidget(to: dash.id, widget: berryWidget)
        dashStore.addWidget(to: dash.id, widget: chainWidget)

        // All 5 unique coordinates gathered automatically across single, aggregate & chain widgets
        XCTAssertEqual(dashStore.allAssignedBlockCoords.count, 5)

        // Ingest polled metrics (HV Buffer + LSC + Oil Tank + Low Diesel Tank + Multi-Slot Oil Berry Drawer)
        dashStore.recordPolledBlockMetrics([
            AssignedBlockMetric(x: 130, y: 64, z: -38, name: "HV Battery Buffer", status: "Charging", progress: nil, progressText: nil, euStored: "12.8M", euCapacity: "16M", euStoredNum: 12_800_000, euCapacityNum: 16_000_000, euPercent: 80, euRate: "+2k", euRateNum: 2048, fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil, itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil),
            AssignedBlockMetric(x: 136, y: 64, z: -38, name: "LSC", status: "Charging", progress: nil, progressText: nil, euStored: "1.42G", euCapacity: "2.50G", euStoredNum: 1_420_000_000, euCapacityNum: 2_500_000_000, euPercent: 56.8, euRate: "+8k", euRateNum: 8192, fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil, itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil),
            AssignedBlockMetric(x: 118, y: 64, z: -40, name: "Super Tank", status: "Active", progress: nil, progressText: nil, euStored: nil, euCapacity: nil, euStoredNum: nil, euCapacityNum: nil, euPercent: nil, euRate: nil, euRateNum: nil, fluidName: "Crude Oil", fluidStored: 3_200_000, fluidCapacity: 4_000_000, fluidPercent: 80.0, itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil),
            AssignedBlockMetric(x: 122, y: 64, z: -40, name: "Super Tank", status: "Low", progress: nil, progressText: nil, euStored: nil, euCapacity: nil, euStoredNum: nil, euCapacityNum: nil, euPercent: nil, euRate: nil, euRateNum: nil, fluidName: "Diesel", fluidStored: 600_000, fluidCapacity: 4_000_000, fluidPercent: 15.0, itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil),
            AssignedBlockMetric(x: 114, y: 65, z: -36, name: "Oak Drawer 2x2", status: "12480 / 16384", progress: nil, progressText: nil, euStored: nil, euCapacity: nil, euStoredNum: nil, euCapacityNum: nil, euPercent: nil, euRate: nil, euRateNum: nil, fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil, itemName: "Oil Berry", itemCount: 12480, itemCapacity: 16384, drawerSlots: [DrawerSlotMetric(slot: 0, itemName: "Oil Berry", itemCount: 12480, itemCapacity: 16384)])
        ])

        // Threshold alarm (< 25%) on 15% Diesel Fuel Tank must emit a 3D alert beacon!
        XCTAssertEqual(dashStore.triggeredWidgetBeacons.count, 1)
        XCTAssertEqual(dashStore.triggeredWidgetBeacons.first?.label, "Diesel Fuel Tank")
        // Option A Tabletop stage lives inside SpatialWM: open by default in Tabletop, auto-hidden in 1:1 Space!
        let store = WMStore(ephemeral: true)
        XCTAssertTrue(store.window(id: WMWindowKind.tabletop.id)?.isOpen == true)
        XCTAssertTrue(store.visibleWindows.contains { $0.kind == .tabletop })
        store.setActiveMode(.immersive)
        XCTAssertFalse(store.visibleWindows.contains { $0.kind == .tabletop })
        store.setActiveMode(.tabletop)
        XCTAssertTrue(store.visibleWindows.contains { $0.kind == .tabletop })
    }

    func testWave123TabletopNonOverlappingDefaultsCompactUndergroundAndQualityTiers() {
        // 1. 4-tier DH quality presets with thermal warning strictly on uncapped Extreme 8x8
        XCTAssertEqual(DhQualityPreset.allCases.count, 4)
        XCTAssertFalse(DhQualityPreset.fast.isThermalWarningTier)
        XCTAssertFalse(DhQualityPreset.ultra.isThermalWarningTier)
        XCTAssertFalse(DhQualityPreset.maxCapped.isThermalWarningTier)
        XCTAssertTrue(DhQualityPreset.extreme8x8.isThermalWarningTier)

        // 2. Tabletop default spawn positions stay inside TabletopVolume and never overlap
        let store = WMStore(ephemeral: true)
        store.ensureTabletopStageActive()
        XCTAssertNil(store.duplicateWindow(id: WMWindowKind.tabletop.id), ".tabletop must never be duplicated")

        let waila = store.open(.waila)
        let alerts = store.open(.alerts)
        let env = store.open(.environment)
        let dash = store.open(.dashboards)
        let opened = [waila.id, alerts.id, env.id, dash.id].compactMap { store.window(id: $0) }
        XCTAssertEqual(opened.count, 4)
        for w in opened {
            let absPos = WMLayoutEngine.defaultTabletopAnchor + w.position
            let half = w.halfSizeMeters(globalScale: store.globalUIScale)
            XCTAssertLessThanOrEqual(abs(absPos.x) + half.x, WMLayoutEngine.tabletopVolumeHalfExtents.x + 0.05)
            XCTAssertLessThanOrEqual(abs(absPos.y) + half.y, WMLayoutEngine.tabletopVolumeHalfExtents.y + 0.05)
        }
        for i in 0..<opened.count {
            for j in (i + 1)..<opened.count {
                let a = opened[i]
                let b = opened[j]
                let boxA = WMLayoutEngine.PanelBox(id: a.id, center: a.position, halfW: a.widthMeters() * 0.5, halfH: a.heightMeters() * 0.5)
                let boxB = WMLayoutEngine.PanelBox(id: b.id, center: b.position, halfW: b.widthMeters() * 0.5, halfH: b.heightMeters() * 0.5)
                XCTAssertFalse(WMLayoutEngine.boxesOverlap(boxA, boxB, marginX: 0.0, marginY: 0.0), "\(a.kind) overlapped \(b.kind)")
            }
        }

        // 3. Tabletop compact underground defaults to true
        let sm = SceneManager()
        XCTAssertTrue(sm.tabletopCompactUnderground)

        // 4. Single worldBlock supports threshold alarms & dim-filtered polling
        let dashStore = CustomDashboardStore(ephemeral: true)
        let custom = dashStore.createBlankDashboard(title: "Steam Tank Check")
        let tankRef = BoundBlockRef(x: -244, y: 67, z: 143, blockName: "Iron Tank Wall", slot: nil, dim: 0)
        let netherRef = BoundBlockRef(x: 12, y: 40, z: 12, blockName: "Lava Tank", slot: nil, dim: -1)
        dashStore.addWidget(to: custom.id, widget: DashboardWidget(
            kind: .progressBar,
            label: "Steam Tank",
            accent: .cyan,
            source: .worldBlock(x: -244, y: 67, z: 143, blockName: "Iron Tank Wall", field: .fluidLevel),
            threshold: DashboardThresholdRule(comparator: .below, thresholdPercent: 60.0, severity: .warn, spawn3DBeacon: true)
        ))
        dashStore.addWidget(to: custom.id, widget: DashboardWidget(
            kind: .metricText,
            label: "Nether Lava",
            accent: .amber,
            source: .multiBlockAggregate(blocks: [tankRef, netherRef], field: .fluidLevel, op: .sum)
        ))
        XCTAssertTrue(dashStore.hasActiveAlertBeaconRules)
        let overworldPolls = dashStore.allAssignedBlockCoordsForPoll(currentDim: 0)
        XCTAssertEqual(overworldPolls.count, 1)
        XCTAssertEqual(overworldPolls.first?.x, -244)
    }

    func testButtonAndInteractionHardeningRegressions() {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wm_audit_\(UUID().uuidString)", isDirectory: true)
        let cache = WMImageCache(directory: tmpDir)
        let store = WMStore(ephemeral: true, imageCache: cache)

        // 1. Focus un-minimizes and clears areAllHidden
        let a = store.open(.alerts)
        store.minimize(id: a.id)
        store.hideAll()
        XCTAssertTrue(store.areAllHidden)
        store.focus(id: a.id)
        XCTAssertFalse(store.areAllHidden)
        XCTAssertFalse(store.window(id: a.id)?.isMinimized ?? true)

        // 2. Closing a locked WAILA window + Undo preserves cached PNG in WMImageCache
        let tinyPngB64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
        let inspectWithPng = InspectResult(
            x: 5, y: 64, z: 5, meta: 0,
            name: "Steam Tank", mod: "Railcraft", category: "Tank",
            status: "Active", statusColor: "#22C55E",
            progress: 0.5, progressText: "50%", euText: "",
            lines: ["1,000,000 / 2,000,000 L"], items: [],
            wailaImage: tinyPngB64, wailaImageWidth: 1, wailaImageHeight: 1,
            wailaError: nil, validateId: nil, isValid: true
        )
        let locked = store.duplicateAndLockWaila(result: inspectWithPng)
        if let cacheKey = locked.payload.cachedImageKey {
            _ = cache.storeBase64Sync(tinyPngB64, forKey: cacheKey)
            store.close(id: locked.id)
            XCTAssertNotNil(cache.image(forKey: cacheKey), "PNG cache should survive close so Undo restores cleanly")
            XCTAssertTrue(store.undo())
            XCTAssertNotNil(store.window(id: locked.id))
        }

        // 3. Position-locked window resists Auto-Tidy & Global Scale moves
        let p = store.popOut(kind: .environment, title: "Pinned Panel", near: SIMD3<Float>(-0.33, 0.14, 0))
        store.togglePositionLocked(id: p.id)
        let posBefore = store.window(id: p.id)?.position
        store.autoTidy(style: .verticalStack)
        XCTAssertEqual(store.window(id: p.id)?.position, posBefore)

        // 4. Cross-mode dashboard rename & close propagation
        let dashStore = CustomDashboardStore(ephemeral: true)
        let dash = dashStore.createBlankDashboard(title: "Steam Wall")
        let popped = store.popOutDashboard(dash)
        store.syncUIsAcrossModes()
        store.syncDashboardTitleAcrossModes(dashboardId: dash.id, title: "Turbine Hall")
        XCTAssertEqual(store.window(id: popped.id)?.title, "Turbine Hall")
        store.setActiveMode(.immersive)
        XCTAssertEqual(store.windows.first(where: { $0.payload.dashboardId == dash.id })?.title, "Turbine Hall")
        store.closeDashboardWindowsAcrossModes(dashboardId: dash.id)
        XCTAssertFalse(store.windows.contains { $0.payload.dashboardId == dash.id })
        store.setActiveMode(.tabletop)
        XCTAssertFalse(store.windows.contains { $0.payload.dashboardId == dash.id })

        // 5. Deleting a dashboard/widget immediately clears triggered 3D alert beacons (no zombies!)
        var latestBeacons: [AlertBeacon] = []
        dashStore.onBeaconsChanged = { latestBeacons = $0 }
        let alarmWidget = DashboardWidget(
            kind: .progressBar,
            label: "Low Diesel",
            accent: .amber,
            source: .worldBlock(x: 10, y: 64, z: 10, blockName: "Diesel Tank", field: .fluidLevel),
            threshold: DashboardThresholdRule(comparator: .below, thresholdPercent: 50.0, severity: .critical, spawn3DBeacon: true)
        )
        dashStore.addWidget(to: dash.id, widget: alarmWidget)
        dashStore.recordPolledBlockMetrics([
            AssignedBlockMetric(x: 10, y: 64, z: 10, name: "Diesel Tank", status: "Low", progress: nil, progressText: nil, euStored: nil, euCapacity: nil, euStoredNum: nil, euCapacityNum: nil, euPercent: nil, euRate: nil, euRateNum: nil, fluidName: "Diesel", fluidStored: 100_000, fluidCapacity: 1_000_000, fluidPercent: 10.0, itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil)
        ])
        XCTAssertEqual(latestBeacons.count, 1)
        dashStore.removeWidget(from: dash.id, widgetId: alarmWidget.id)
        XCTAssertTrue(dashStore.triggeredWidgetBeacons.isEmpty)
        XCTAssertTrue(latestBeacons.isEmpty)

        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testGhostTabletopInImmersiveFailedValidateAndCrossDimLockedWailaRegressions() {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wm_d5_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let cache = WMImageCache(directory: tmpDir)
        let store = WMStore(ephemeral: true, imageCache: cache)

        // 1. Entering .immersive closes & undocks .tabletop and guards open/popOut/toggle/restore/focus
        let alerts = store.open(.alerts)
        store.setActiveMode(.immersive)
        XCTAssertFalse(store.window(id: WMWindowKind.tabletop.id)?.isOpen ?? true)
        XCTAssertFalse(store.openWindows.contains { $0.kind == .tabletop })
        XCTAssertFalse(store.minimizedWindows.contains { $0.kind == .tabletop })
        XCTAssertFalse(store.hasStatusBarWindows)

        let attemptedOpen = store.open(.tabletop)
        XCTAssertFalse(attemptedOpen.isOpen)
        let attemptedPopOut = store.popOut(kind: .tabletop)
        XCTAssertEqual(attemptedPopOut.id, WMWindowKind.tabletop.id)
        XCTAssertFalse(attemptedPopOut.isOpen)
        store.toggle(.tabletop)
        XCTAssertFalse(store.window(id: WMWindowKind.tabletop.id)?.isOpen ?? true)
        store.restore(id: WMWindowKind.tabletop.id)
        XCTAssertFalse(store.window(id: WMWindowKind.tabletop.id)?.isOpen ?? true)
        store.focus(id: WMWindowKind.tabletop.id)
        XCTAssertFalse(store.window(id: WMWindowKind.tabletop.id)?.isOpen ?? true)

        // 2. Failed validate on live locked WAILA preserves "Steam Tank" title/metadata & cached PNG (never overwrites with "Air")
        let tinyPngB64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
        let steamTankInspect = InspectResult(
            x: -244, y: 67, z: 143, meta: 0,
            name: "Steam Tank", mod: "Railcraft", category: "Tank",
            status: "Active", statusColor: "#22C55E",
            progress: 0.65, progressText: "65%", euText: "120 EU/t",
            lines: ["1,300,000 / 2,000,000 L"], items: [],
            wailaImage: tinyPngB64, wailaImageWidth: 1, wailaImageHeight: 1,
            wailaError: nil, validateId: nil, isValid: true
        )
        let steamCard = store.duplicateAndLockWaila(result: steamTankInspect, dim: 0)
        if let cacheKey = steamCard.payload.cachedImageKey {
            _ = cache.storeBase64Sync(tinyPngB64, forKey: cacheKey)
        }
        let failedValidate = InspectResult(
            x: -244, y: 67, z: 143, meta: 0,
            name: "Air", mod: "", category: "validate",
            status: "Missing", statusColor: "#EF4444",
            progress: -1, progressText: "", euText: "",
            lines: [], items: [],
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: "Target block removed", validateId: steamCard.id, isValid: false
        )
        store.applyLiveWailaUpdate(failedValidate)
        XCTAssertEqual(store.window(id: steamCard.id)?.title, "Steam Tank")
        XCTAssertEqual(store.window(id: steamCard.id)?.payload.lockedSnapshot?.name, "Steam Tank")
        XCTAssertEqual(store.window(id: steamCard.id)?.payload.lockedSnapshot?.euText, "120 EU/t")
        XCTAssertEqual(store.window(id: steamCard.id)?.payload.validationError, "Target block removed")
        if let cacheKey = steamCard.payload.cachedImageKey {
            XCTAssertNotNil(cache.image(forKey: cacheKey))
        }

        // Lightweight category == "validate" success clears validationError while preserving rich metadata
        let okValidate = InspectResult(
            x: -244, y: 67, z: 143, meta: 0,
            name: "Steam Tank", mod: "", category: "validate",
            status: "Valid", statusColor: "#22C55E",
            progress: -1, progressText: "", euText: "",
            lines: [], items: [],
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: nil, validateId: steamCard.id, isValid: true
        )
        store.applyLiveWailaUpdate(okValidate)
        XCTAssertNil(store.window(id: steamCard.id)?.payload.validationError)
        XCTAssertEqual(store.window(id: steamCard.id)?.payload.lockedSnapshot?.lines, ["1,300,000 / 2,000,000 L"])

        // 3. Cross-dim locked WAILA filtering skips cards from other dimensions while allowing nil-dim legacy cards
        let netherCard = store.duplicateAndLockWaila(result: makeSampleInspect(x: 12, y: 40, z: 12, name: "Nether Pump"), dim: -1)
        let legacyCard = store.duplicateAndLockWaila(result: makeSampleInspect(x: 1, y: 64, z: 1, name: "Legacy Tank"))
        XCTAssertEqual(netherCard.payload.lockedDim, -1)
        XCTAssertEqual(netherCard.presentation, .floating)

        let overworldLiveIds = Set(store.eligibleLiveWailaWindows(forDim: 0).map(\.id))
        XCTAssertTrue(overworldLiveIds.contains(steamCard.id))
        XCTAssertTrue(overworldLiveIds.contains(legacyCard.id))
        XCTAssertFalse(overworldLiveIds.contains(netherCard.id), "Nether card must be skipped while player is in Overworld (dim 0)")

        let netherValIds = Set(store.eligibleLockedWailaWindowsForValidation(forDim: -1).map(\.id))
        XCTAssertTrue(netherValIds.contains(netherCard.id))
        XCTAssertTrue(netherValIds.contains(legacyCard.id))
        XCTAssertFalse(netherValIds.contains(steamCard.id), "Overworld card must be skipped while player is in Nether (dim -1)")

        // 4. Minimizing a lock group preserves it; tiny endResize still bumps layoutVersion; closing already-closed singleton is a no-op
        let env = store.open(.environment)
        guard let grp = store.lockWindowsTogether([alerts.id, env.id], name: "Pair") else {
            return XCTFail("Expected lock group creation")
        }
        store.setLockGroupMinimized(id: grp.id, minimized: true)
        XCTAssertNotNil(store.lockGroup(for: grp.id), "Minimizing a lock group must NOT prune it")
        store.setLockGroupMinimized(id: grp.id, minimized: false)

        let versionBeforeTinyResize = store.layoutVersion
        store.beginResize(id: env.id, corner: .bottomRight)
        store.endResize(id: env.id)
        XCTAssertNotEqual(store.layoutVersion, versionBeforeTinyResize, "endResize must markDirty even on tiny <=0.002 resize")

        store.close(.dashboards)
        let undoBeforeNoOpClose = store.undoLabel
        store.close(.dashboards)
        XCTAssertEqual(store.undoLabel, undoBeforeNoOpClose, "Closing an already-closed singleton must not spam Undo")
    }

    func testCloseButtonsAcrossSingletonsPopOutsStatusBarAndDockedClusters() {
        let store = WMStore(ephemeral: true)
        store.close(.tabletop)

        // 1. Built-in singleton + pop-out + status-bar capsule close cleanly
        let alerts = store.open(.alerts)
        let env = store.open(.environment)
        let pop = store.popOut(kind: .waila, title: "Pop WAILA", near: SIMD3<Float>(0.35, 0.05, 0))
        store.setPresentation(id: env.id, mode: .statusBar)

        XCTAssertTrue(store.visibleWindows.contains { $0.id == alerts.id })
        XCTAssertTrue(store.visibleWindows.contains { $0.id == env.id && $0.presentation == .statusBar })
        XCTAssertTrue(store.visibleWindows.contains { $0.id == pop.id })

        store.close(id: env.id)
        XCTAssertFalse(store.visibleWindows.contains { $0.id == env.id }, "Closing a Status Bar capsule must remove it from visibleWindows")
        XCTAssertEqual(store.window(id: env.id)?.isOpen, false)

        store.close(id: pop.id)
        XCTAssertNil(store.window(id: pop.id), "Closing a pop-out instance must prune it")
        XCTAssertTrue(store.undo(), "Undo must restore closed pop-out window")
        XCTAssertNotNil(store.window(id: pop.id))

        // Clean slate before deterministic snap test so no other open card competes as a snap target
        store.close(id: pop.id)
        store.close(id: alerts.id)

        // 2. Closing a docked child clears Master status on parent; closing Master detaches remaining children
        let root = store.popOut(kind: .dashboards, title: "Master Card", near: SIMD3<Float>(0, 0.08, 0))
        let childA = store.popOut(kind: .custom("a"), title: "Child A", near: SIMD3<Float>(0.85, 0.08, 0))
        let spacing = WMLayoutEngine.horizontalArcSpacing(
            halfW1: root.widthMeters() * 0.5,
            halfW2: childA.widthMeters() * 0.5,
            radialOffset: 0
        )
        store.beginDrag(id: childA.id)
        store.updateDrag(id: childA.id, deltaWorkspace: SIMD3<Float>(root.position.x + spacing - childA.position.x, root.position.y - childA.position.y, 0))
        store.endDrag(id: childA.id)

        XCTAssertEqual(store.window(id: childA.id)?.dock?.parentId, root.id)
        XCTAssertTrue(store.isDockMaster(id: root.id))
        store.close(id: childA.id)
        XCTAssertNil(store.window(id: childA.id))
        XCTAssertFalse(store.isDockMaster(id: root.id), "Closing the last snapped child must immediately clear Master status")

        // Restore childA via Undo, then close Master and verify childA detaches without being orphaned
        XCTAssertTrue(store.undo())
        XCTAssertTrue(store.isDockMaster(id: root.id))
        store.close(id: root.id)
        XCTAssertNil(store.window(id: root.id))
        XCTAssertNotNil(store.window(id: childA.id))
        XCTAssertNil(store.window(id: childA.id)?.dock, "Closing a docked Master must cleanly detach its children")

        // 3. Reopening ControlHub from 1:1 Space escape pill releases prior singleton ownership so new instance is never self-dismissed
        let sm = SceneManager()
        let firstHub = UUID()
        let reopenedHub = UUID()
        XCTAssertTrue(sm.claimControlHubInstance(firstHub))
        XCTAssertFalse(sm.claimControlHubInstance(reopenedHub), "Concurrent duplicate ControlHub must be rejected")
        sm.prepareControlHubReopen()
        XCTAssertTrue(sm.claimControlHubInstance(reopenedHub), "Intentional reopen must allow the new ControlHub to claim singleton ownership")
    }
}
