import XCTest
import simd
@testable import GTNHVision

@MainActor
final class WMLayoutAndPersistenceTests: XCTestCase {

    private let tinyPngB64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="

    private func makeWindow(
        id: String,
        kind: WMWindowKind = .waila,
        pos: SIMD3<Float> = .zero,
        presentation: WMPresentationMode = .floating,
        dock: WMDockAttachment? = nil,
        isPositionLocked: Bool = false,
        isOpen: Bool = true,
        isMinimized: Bool = false,
        zOrder: Int = 1
    ) -> WMWindow {
        WMWindow(
            id: id,
            kind: kind,
            title: kind.defaultTitle,
            customName: nil,
            baseWidthPt: Double(kind.defaultSizePt.width),
            baseHeightPt: Double(kind.defaultSizePt.height),
            userScale: 1.0,
            positionVec: WMVEC3(pos),
            isOpen: isOpen,
            isMinimized: isMinimized,
            presentation: presentation,
            dock: dock,
            lockGroupId: nil,
            isPositionLocked: isPositionLocked,
            payload: .live,
            zOrder: zOrder,
            isPopOutInstance: true
        )
    }

    private func makeSnapshot(anchorX: Float = 0, windows: [WMWindow] = []) -> WMLayoutSnapshot {
        WMLayoutSnapshot(
            windows: windows,
            lockGroups: [],
            globalUIScale: 1.0,
            areAllHidden: false,
            syncDockedResize: true,
            workspaceAnchor: WMVEC3(x: anchorX, y: 0, z: 0)
        )
    }

    // MARK: - 1. WMLayoutEngine Pure Math (Orbit, Poses, Clamping, Overlap, Snap, Cycles, Auto-Tidy)

    func testLayoutEngineOrbitFacingPosesAndClamping() {
        // Orbit round-trip & clamping
        let p = SIMD3<Float>(0.8, 0.15, -0.1)
        let (worldPos, orient) = WMLayoutEngine.projectToOrbit(p)
        let back = WMLayoutEngine.unprojectFromOrbit(worldPos)
        XCTAssertEqual(back.x, p.x, accuracy: 0.005)
        XCTAssertEqual(back.y, p.y, accuracy: 0.002)
        XCTAssertEqual(back.z, p.z, accuracy: 0.005)
        XCTAssertEqual(simd_length(orient.vector), 1.0, accuracy: 0.001)

        // facingRotation: panel at (0,0,-2) facing viewer at (0,0,0) -> +Z already faces viewer (angle ~0)
        let rotFront = WMLayoutEngine.facingRotation(from: SIMD3<Float>(0, 0, -2), toward: SIMD3<Float>(0, 0, 0))
        let fwdFront = rotFront.act(SIMD3<Float>(0, 0, 1))
        XCTAssertEqual(fwdFront.z, 1.0, accuracy: 0.001)

        // Coincident panel & viewer returns identity quaternion safely
        let rotSame = WMLayoutEngine.facingRotation(from: SIMD3<Float>(1, 2, 3), toward: SIMD3<Float>(1, 2, 3))
        XCTAssertEqual(rotSame.angle, 0.0, accuracy: 0.001)

        // orbitWorkspacePose clamps radius [0.95, 2.55] and Y [pivot.y - 0.65, pivot.y + 0.65]
        let pivot = SIMD3<Float>(0, 1.5, 0)
        let (tooFar, _) = WMLayoutEngine.orbitWorkspacePose(around: pivot, proposedWorldPos: SIMD3<Float>(10, 5, 0))
        let horizFar = hypot(tooFar.x - pivot.x, tooFar.z - pivot.z)
        XCTAssertEqual(horizFar, 2.55, accuracy: 0.005)
        XCTAssertEqual(tooFar.y, pivot.y + 0.65, accuracy: 0.005)

        let (tooClose, _) = WMLayoutEngine.orbitWorkspacePose(around: pivot, proposedWorldPos: SIMD3<Float>(0.1, -5, 0))
        let horizClose = hypot(tooClose.x - pivot.x, tooClose.z - pivot.z)
        XCTAssertEqual(horizClose, 0.95, accuracy: 0.005)
        XCTAssertEqual(tooClose.y, pivot.y - 0.65, accuracy: 0.005)

        // Zero horizontal offset uses safe default front placement
        let (zeroOff, _) = WMLayoutEngine.orbitWorkspacePose(around: pivot, proposedWorldPos: pivot)
        XCTAssertLessThan(zeroOff.z, pivot.z - 0.9)

        // tabletopWorkspacePose bounds
        let (ttPose, _) = WMLayoutEngine.tabletopWorkspacePose(proposedPos: SIMD3<Float>(5, -5, 5))
        XCTAssertEqual(ttPose.x, 0.55, accuracy: 0.001)
        XCTAssertEqual(ttPose.y, -0.24, accuracy: 0.001)
        XCTAssertEqual(ttPose.z, 0.34, accuracy: 0.001)

        // clampPosition tabletop vs immersive
        let half = SIMD2<Float>(0.15, 0.12)
        let ttClamped = WMLayoutEngine.clampPosition(SIMD3<Float>(10, 10, 10), halfSize: half, mode: .tabletop)
        let immClamped = WMLayoutEngine.clampPosition(SIMD3<Float>(10, 10, 10), halfSize: half, mode: .immersive)
        XCTAssertLessThan(ttClamped.x, immClamped.x)
        XCTAssertEqual(ttClamped.z, 0.26, accuracy: 0.001)
        XCTAssertEqual(immClamped.y, 0.95, accuracy: 0.001)
        XCTAssertEqual(immClamped.z, 0.72, accuracy: 0.001)
    }

    func testBoxesOverlapSnapAllFourEdgesDockCycleBreakingAndAllAutoTidyStyles() {
        // boxesOverlap: same Z overlaps, distant Z (> 0.22m) does NOT overlap
        let boxA = WMLayoutEngine.PanelBox(id: "a", center: SIMD3<Float>(0, 0, 0), halfW: 0.15, halfH: 0.12)
        let boxB = WMLayoutEngine.PanelBox(id: "b", center: SIMD3<Float>(0.10, 0, 0), halfW: 0.15, halfH: 0.12)
        let boxFarZ = WMLayoutEngine.PanelBox(id: "c", center: SIMD3<Float>(0.10, 0, 0.30), halfW: 0.15, halfH: 0.12)
        XCTAssertTrue(WMLayoutEngine.boxesOverlap(boxA, boxB))
        XCTAssertFalse(WMLayoutEngine.boxesOverlap(boxA, boxFarZ))

        // findSnapCandidate across all 4 edges (.left, .right, .top, .bottom)
        let target = makeWindow(id: "target", kind: .waila, pos: SIMD3<Float>(0, 0, 0))
        let mover = makeWindow(id: "mover", kind: .alerts, pos: SIMD3<Float>(2, 2, 0))
        let tHalf = target.halfSizeMeters()
        let mHalf = mover.halfSizeMeters()
        let dx = WMLayoutEngine.horizontalArcSpacing(halfW1: tHalf.x, halfW2: mHalf.x, radialOffset: 0)
        let dy = tHalf.y + mHalf.y + WMLayoutEngine.dockGapY

        let edgeProbes: [(WMDockEdge, SIMD3<Float>)] = [
            (.right, SIMD3<Float>(dx + 0.01, 0, 0)),
            (.left, SIMD3<Float>(-dx - 0.01, 0, 0)),
            (.top, SIMD3<Float>(0, dy + 0.01, 0)),
            (.bottom, SIMD3<Float>(0, -dy - 0.01, 0))
        ]
        for (expectedEdge, probePos) in edgeProbes {
            let cand = WMLayoutEngine.findSnapCandidate(
                sourceId: "mover",
                proposedPos: probePos,
                windows: [target, mover],
                movingClusterIds: ["mover"],
                globalScale: 1.0
            )
            XCTAssertEqual(cand?.edge, expectedEdge, "Expected snap on \(expectedEdge)")
            XCTAssertEqual(cand?.targetId, "target")
        }

        // Excessive Z delta (> snapMaxZDiffMeters) prevents snapping
        let tooDeep = WMLayoutEngine.findSnapCandidate(
            sourceId: "mover",
            proposedPos: SIMD3<Float>(dx, 0, 0.40),
            windows: [target, mover],
            movingClusterIds: ["mover"],
            globalScale: 1.0
        )
        XCTAssertNil(tooDeep)

        // resolveDockedLayout breaks 2-node cycles, self-dock, and invisible-parent docks cleanly
        var cyclic: [WMWindow] = [
            makeWindow(id: "a", pos: SIMD3<Float>(0, 0, 0), dock: WMDockAttachment(parentId: "b", edge: .left, slideOffset: 0)),
            makeWindow(id: "b", pos: SIMD3<Float>(0.5, 0, 0), dock: WMDockAttachment(parentId: "a", edge: .right, slideOffset: 0)),
            makeWindow(id: "self", pos: SIMD3<Float>(1.0, 0, 0), dock: WMDockAttachment(parentId: "self", edge: .top, slideOffset: 0)),
            makeWindow(id: "hiddenParent", pos: .zero, isOpen: false),
            makeWindow(id: "orphan", pos: SIMD3<Float>(-0.5, 0, 0), dock: WMDockAttachment(parentId: "hiddenParent", edge: .bottom, slideOffset: 0))
        ]
        WMLayoutEngine.resolveDockedLayout(&cyclic, globalScale: 1.0)
        XCTAssertNil(cyclic[0].dock)
        XCTAssertNil(cyclic[1].dock)
        XCTAssertNil(cyclic[2].dock)
        XCTAssertNil(cyclic[4].dock)

        // applyAutoTidy all 4 styles + isPositionLocked exemption
        for style in WMArrangeStyle.allCases {
            var wins = [
                makeWindow(id: "w1", kind: .waila, pos: SIMD3<Float>(0.9, 0.5, 0), zOrder: 1),
                makeWindow(id: "w2", kind: .alerts, pos: SIMD3<Float>(0.9, 0.5, 0), zOrder: 2),
                makeWindow(id: "w3", kind: .environment, pos: SIMD3<Float>(0.9, 0.5, 0), zOrder: 3),
                makeWindow(id: "locked", kind: .dashboards, pos: SIMD3<Float>(-0.42, 0.19, 0.05), isPositionLocked: true, zOrder: 4)
            ]
            WMLayoutEngine.applyAutoTidy(style: style, windows: &wins, globalScale: 1.0, mode: .immersive)
            XCTAssertEqual(wins[3].position, SIMD3<Float>(-0.42, 0.19, 0.05), "Locked window must not move in \(style)")
            XCTAssertNotEqual(wins[0].position, wins[1].position, "Movable windows must separate in \(style)")
        }
    }

    // MARK: - 2. WMHistoryStack Capacity, Dedup, Undo/Redo & Branch Clearing

    func testHistoryStackCapacityDedupUndoRedoAndBranchClear() {
        let stack = WMHistoryStack(maxDepth: 5)
        XCTAssertFalse(stack.canUndo)
        XCTAssertFalse(stack.canRedo)

        // Duplicate consecutive snapshot is deduplicated
        let s0 = makeSnapshot(anchorX: 0)
        stack.record(label: "Move 0", before: s0)
        stack.record(label: "Move 0 dup", before: s0)
        XCTAssertEqual(stack.undoStack.count, 1)

        // Exceed capacity (5) evicts oldest entries
        for i in 1...7 {
            stack.record(label: "Step \(i)", before: makeSnapshot(anchorX: Float(i)))
        }
        XCTAssertEqual(stack.undoStack.count, 5)
        XCTAssertEqual(stack.undoLabel, "Step 7")

        // Undo -> Redo round-trip
        let current = makeSnapshot(anchorX: 8)
        let restored = stack.undo(current: current)
        XCTAssertEqual(restored?.workspaceAnchor.x, 7)
        XCTAssertTrue(stack.canRedo)
        XCTAssertEqual(stack.redoLabel, "Step 7")

        let redone = stack.redo(current: restored!)
        XCTAssertEqual(redone?.workspaceAnchor.x, 8)
        XCTAssertFalse(stack.canRedo)

        // Recording a new mutation after undo clears redo branch
        _ = stack.undo(current: current)
        XCTAssertTrue(stack.canRedo)
        stack.record(label: "Branch", before: makeSnapshot(anchorX: 99))
        XCTAssertFalse(stack.canRedo)

        stack.clear()
        XCTAssertFalse(stack.canUndo)
        XCTAssertFalse(stack.canRedo)
    }

    // MARK: - 3. WMPersistence Schema Migration (v1..v4) & Corrupt JSON Recovery

    func testPersistenceMigrationsAndCorruptJsonRecovery() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wm_persist_mig_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("state.json")
        let persistence = WMPersistence(fileURL: fileURL)

        // Missing file -> nil
        XCTAssertNil(persistence.load())

        // Corrupt JSON -> nil (no crash)
        try Data("{not valid json!!!".utf8).write(to: fileURL)
        XCTAssertNil(persistence.load())

        // Legacy v1/v2/v3 persisted state with out-of-bounds Tabletop anchor & worldPinned tabletop -> migrated cleanly on WMStore init!
        for legacyVersion in [1, 2, 3] {
            var legacyTabletopWin = makeWindow(
                id: WMWindowKind.tabletop.id,
                kind: .tabletop,
                pos: SIMD3<Float>(0.9, 0.8, 0.5),
                presentation: .worldPinned(x: 1, y: 2, z: 3)
            )
            legacyTabletopWin.isPopOutInstance = false
            let legacySnap = WMLayoutSnapshot(
                windows: [legacyTabletopWin],
                lockGroups: [],
                globalUIScale: 1.0,
                areAllHidden: false,
                syncDockedResize: true,
                workspaceAnchor: WMVEC3(x: 0, y: 0, z: 0.90)
            )
            let doc = WMPersistedStateV2(
                schemaVersion: legacyVersion,
                activeMode: .immersive,
                modeSnapshots: [WMViewMode.tabletop.rawValue: legacySnap],
                presets: [
                    WMPreset(id: "p1", name: "Old", mode: .tabletop, createdAt: Date(), updatedAt: Date(), snapshot: legacySnap)
                ]
            )
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            try enc.encode(doc).write(to: fileURL)

            let store = WMStore(ephemeral: false, persistence: persistence)
            XCTAssertEqual(store.activeMode, .tabletop, "Cold launch must force .tabletop (v\(legacyVersion))")
            XCTAssertEqual(store.workspaceAnchor(for: .tabletop), WMLayoutEngine.defaultTabletopAnchor)
            XCTAssertEqual(store.window(id: WMWindowKind.tabletop.id)?.presentation, .floating)
            XCTAssertEqual(store.presets.first?.snapshot.workspaceAnchor.simd, WMLayoutEngine.defaultTabletopAnchor)
        }

        persistence.deleteStore()
        XCTAssertNil(persistence.load())
    }

    // MARK: - 4. WMImageCache Store, Disk Reload, Evict & Invalid Input Handling

    func testImageCacheStoreReloadRemoveAndInvalidInputs() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wm_img_cache_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let cache = WMImageCache(directory: tmpDir)
        XCTAssertNil(cache.storeBase64Sync("not-valid-base64!!!", forKey: "bad"))
        XCTAssertNil(cache.store(pngData: Data(), forKey: "empty"))
        XCTAssertNil(cache.store(pngData: Data([0x01, 0x02, 0x03]), forKey: "corrupt"))

        let key = "unsafe/key:with spaces?"
        XCTAssertNotNil(cache.storeBase64Sync(tinyPngB64, forKey: key))
        XCTAssertNotNil(cache.image(forKey: key))

        cache.remove(forKey: key)
        XCTAssertNil(cache.image(forKey: key))
    }

    // MARK: - 5. WMStore Modes, Presentations, Duplication & Live/Frozen WAILA

    func testWMStorePresentationGuardsModeSwitchingAndFrozenWailaMerge() {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wm_store_live_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = WMStore(ephemeral: true, imageCache: WMImageCache(directory: tmpDir))

        // .tabletop cannot be worldPinned or duplicated
        store.setPresentation(id: WMWindowKind.tabletop.id, mode: .worldPinned(x: 1, y: 64, z: 2))
        XCTAssertEqual(store.window(id: WMWindowKind.tabletop.id)?.presentation, .floating)
        XCTAssertNil(store.duplicateWindow(id: WMWindowKind.tabletop.id))

        // Normal window supports floating -> statusBar -> worldPinned -> floating via cyclePresentation
        let alerts = store.open(.alerts)
        store.cyclePresentation(id: alerts.id, worldBlock: (10, 64, -20))
        XCTAssertEqual(store.window(id: alerts.id)?.presentation, .statusBar)
        XCTAssertTrue(store.hasStatusBarWindows)
        store.cyclePresentation(id: alerts.id, worldBlock: (10, 64, -20))
        XCTAssertEqual(store.window(id: alerts.id)?.presentation, .worldPinned(x: 10, y: 64, z: -20))
        XCTAssertTrue(store.hasWorldPinnedWindows)
        store.cyclePresentation(id: alerts.id, worldBlock: (10, 64, -20))
        XCTAssertEqual(store.window(id: alerts.id)?.presentation, .floating)

        // Mode switching clears undo stack & preserves separate mode snapshots
        store.renameWindow(id: alerts.id, name: "Tabletop Alerts")
        XCTAssertTrue(store.canUndo)
        store.setActiveMode(.immersive)
        XCTAssertEqual(store.activeMode, .immersive)
        XCTAssertFalse(store.canUndo)
        store.setActiveMode(.tabletop)
        XCTAssertEqual(store.window(id: alerts.id)?.displayTitle, "Tabletop Alerts")

        // Frozen vs live WAILA: explicit validateId overrides frozen state & empty ack preserves EU/progress text
        let initialInspect = InspectResult(
            x: 5, y: 64, z: 6, meta: 0,
            name: "EBF", mod: "GregTech", category: "Machine",
            status: "Running", statusColor: "#22C55E",
            progress: 0.72, progressText: "72%", euText: "512 EU/t",
            lines: ["Coil: Kanthal"], items: [],
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: nil, validateId: nil, isValid: true
        )
        let locked = store.duplicateAndLockWaila(result: initialInspect, liveAutoUpdate: false)
        XCTAssertFalse(locked.payload.isLiveAutoUpdateEnabled)

        // Generic live update (no validateId) ignored while frozen
        let genericUpdate = InspectResult(
            x: 5, y: 64, z: 6, meta: 0,
            name: "Ignored Update", mod: "GregTech", category: "Machine",
            status: "Idle", statusColor: "#888888",
            progress: 0, progressText: "", euText: "",
            lines: [], items: [],
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: nil, validateId: nil, isValid: true
        )
        store.applyLiveWailaUpdate(genericUpdate)
        XCTAssertEqual(store.window(id: locked.id)?.title, "EBF")

        // Explicit lightweight validation ack (matching validateId, empty euText/progressText) preserves existing EU/progress!
        let lightAck = InspectResult(
            x: 5, y: 64, z: 6, meta: 0,
            name: "EBF", mod: "", category: "",
            status: "Valid", statusColor: "#22C55E",
            progress: -1, progressText: "", euText: "",
            lines: [], items: [],
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: nil, validateId: locked.id, isValid: true
        )
        store.applyLiveWailaUpdate(lightAck)
        XCTAssertEqual(store.window(id: locked.id)?.payload.lockedSnapshot?.euText, "512 EU/t")
        XCTAssertEqual(store.window(id: locked.id)?.payload.lockedSnapshot?.progressText, "72%")
        XCTAssertEqual(store.window(id: locked.id)?.payload.lockedSnapshot?.status, "Running")

        // Explicit invalid validation sets validationError
        let brokenAck = InspectResult(
            x: 5, y: 64, z: 6, meta: 0,
            name: "Air", mod: "", category: "",
            status: "Missing", statusColor: "#EF4444",
            progress: -1, progressText: "", euText: "",
            lines: [], items: [],
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: "Block removed", validateId: locked.id, isValid: false
        )
        store.applyLiveWailaUpdate(brokenAck)
        XCTAssertEqual(store.window(id: locked.id)?.payload.validationError, "Block removed")
        XCTAssertEqual(store.window(id: locked.id)?.title, "EBF")
    }

    func testDomain5GeometryCycleTailAndDuplicateWindowDeduplicationRegressions() throws {
        // 1. boxesOverlap at z = -0.20 matches cylindrical horizontalArcSpacing (no false vertical ejection!)
        let parent = makeWindow(id: "parent", kind: .waila, pos: SIMD3<Float>(0, 0, -0.20))
        let childHalf = makeWindow(id: "child", kind: .alerts).halfSizeMeters()
        let parentHalf = parent.halfSizeMeters()
        let dockedPos = WMLayoutEngine.dockedPosition(
            childHalf: childHalf,
            parentPos: parent.position,
            parentHalf: parentHalf,
            edge: .right,
            slideOffset: 0
        )
        let parentBox = WMLayoutEngine.PanelBox(id: parent.id, center: parent.position, halfW: parentHalf.x, halfH: parentHalf.y)
        let childBox = WMLayoutEngine.PanelBox(id: "child", center: dockedPos, halfW: childHalf.x, halfH: childHalf.y)
        XCTAssertFalse(
            WMLayoutEngine.boxesOverlap(parentBox, childBox),
            "Docked neighbor at z = -0.20 must NOT falsely overlap parent under cylindrical arc spacing"
        )

        var dockedPair = [
            parent,
            makeWindow(id: "child", kind: .alerts, pos: dockedPos, dock: WMDockAttachment(parentId: "parent", edge: .right, slideOffset: 0))
        ]
        WMLayoutEngine.resolveDockedLayout(&dockedPair, globalScale: 1.0, clampMode: .immersive)
        XCTAssertEqual(dockedPair[1].dock?.slideOffset ?? 99, 0, accuracy: 0.001)
        XCTAssertEqual(dockedPair[1].position.y, parent.position.y, accuracy: 0.001)

        // 2. sanitizeDockGraph clears BOTH nodes of a 2-node cycle a <-> b while preserving tail descendant c -> a
        var cycleWithTail = [
            makeWindow(id: "a", pos: SIMD3<Float>(0, 0, 0), dock: WMDockAttachment(parentId: "b", edge: .left, slideOffset: 0)),
            makeWindow(id: "b", pos: SIMD3<Float>(0.5, 0, 0), dock: WMDockAttachment(parentId: "a", edge: .right, slideOffset: 0)),
            makeWindow(id: "c", pos: SIMD3<Float>(-0.5, 0, 0), dock: WMDockAttachment(parentId: "a", edge: .bottom, slideOffset: 0))
        ]
        WMLayoutEngine.sanitizeDockGraph(&cycleWithTail)
        XCTAssertNil(cycleWithTail[0].dock)
        XCTAssertNil(cycleWithTail[1].dock)
        XCTAssertEqual(cycleWithTail[2].dock?.parentId, "a")

        // 3. Duplicate window IDs & out-of-range scales in persisted state deduplicate safely without crashing
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wm_dup_ids_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("dup_state.json")
        let persistence = WMPersistence(fileURL: fileURL)
        var dup1 = makeWindow(id: "dup.card", kind: .alerts, pos: SIMD3<Float>(0.1, 0.0, 0))
        dup1.title = "First Wins"
        dup1.userScale = 99.0
        var dup2 = makeWindow(id: "dup.card", kind: .alerts, pos: SIMD3<Float>(0.2, 0.0, 0))
        dup2.title = "Second Dropped"
        let snap = makeSnapshot(windows: [dup1, dup2])
        let doc = WMPersistedStateV2(
            schemaVersion: WMPersistedStateV2.currentSchemaVersion,
            activeMode: .tabletop,
            modeSnapshots: [WMViewMode.tabletop.rawValue: snap],
            presets: [
                WMPreset(id: "p_dup", name: "DupPreset", mode: .tabletop, createdAt: Date(), updatedAt: Date(), snapshot: snap)
            ]
        )
        XCTAssertTrue(persistence.save(doc))
        let store = WMStore(ephemeral: false, persistence: persistence)
        let matching = store.windows.filter { $0.id == "dup.card" }
        XCTAssertEqual(matching.count, 1)
        XCTAssertEqual(matching.first?.title, "First Wins")
        XCTAssertEqual(matching.first?.userScale ?? 0, Double(WMWindow.maxScale), accuracy: 0.001)
        XCTAssertEqual(store.presets.first?.snapshot.windows.filter { $0.id == "dup.card" }.count, 1)

        // 4. Sanitized image cache strips leading dots so files never become hidden dotfiles
        let cache = WMImageCache(directory: tmpDir)
        XCTAssertNotNil(cache.storeBase64Sync(tinyPngB64, forKey: "..hidden_key"))
        XCTAssertNotNil(cache.image(forKey: "..hidden_key"))
    }
}
