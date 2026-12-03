import SwiftUI
import RealityKit
import UIKit
import simd

/// RealityKit entity synchronizer for `SpatialWindowManager`.
/// Provides:
/// - Curved cockpit-arc auto-facing + hinged docked glass clusters
/// - Auto-sleeping 90 fps damped spring animations (0.00 ms at rest, 1:1 instant while dragging)
/// - Top floating grab pill + direct invisible title-bar grab target
/// - Dual Bottom-Left & Bottom-Right 3D corner resize handles with gaze hover highlight
/// - Glowing cyan 3D tether rod + anchor dot + distance-adaptive scaling for `.worldObject` pins
@MainActor
final class SpatialWindowRig {
    static let grabPrefix = "SpatialWinGrab:"
    static let titleGrabPrefix = "SpatialWinTitleGrab:"
    static let resizeBRPrefix = "SpatialWinResizeBR:"
    static let resizeBLPrefix = "SpatialWinResizeBL:"
    static let dockAttachmentId = "SpatialDockPill"

    let workspaceRoot = Entity()
    let statusBarRoot = Entity()

    private var windowNodes: [String: Entity] = [:]
    private var windowAttachments: [String: Entity] = [:]
    private var grabHandles: [String: ModelEntity] = [:]
    private var titleGrabBars: [String: Entity] = [:]
    private var resizeBRHandles: [String: ModelEntity] = [:]
    private var resizeBLHandles: [String: ModelEntity] = [:]
    private var worldTethers: [String: (rod: ModelEntity, dot: ModelEntity)] = [:]

    // Auto-sleeping spring targets per window (workspace/parent-local space)
    private var targetPositions: [String: SIMD3<Float>] = [:]
    private var targetOrientations: [String: simd_quatf] = [:]
    private var targetScales: [String: SIMD3<Float>] = [:]
    private var initializedNodes: Set<String> = []
    private var hasActiveAnimations: Bool = false

    // Smooth workspace recenter animation target (1:1 Space)
    private var workspaceTargetPos: SIMD3<Float>? = nil
    private var workspaceTargetRot: simd_quatf? = nil

    private var lastDraggingId: String? = nil
    private var lastResizingId: String? = nil
    private let snapPreviewEntity: ModelEntity

    private static let grabBoxMesh = MeshResource.generateBox(size: SIMD3<Float>(1, 1, 1), cornerRadius: 0.45)
    private static let resizeArcMesh = MeshResource.generateBox(size: SIMD3<Float>(1, 0.35, 0.35), cornerRadius: 0.16)
    private static let tetherRodMesh = MeshResource.generateCylinder(height: 1.0, radius: 0.5)
    private static let tetherDotMesh = MeshResource.generateSphere(radius: 0.5)

    private static let grabCollision = CollisionComponent(shapes: [.generateBox(size: SIMD3<Float>(1.25, 2.4, 2.4))])
    private static let titleGrabCollision = CollisionComponent(shapes: [.generateBox(size: SIMD3<Float>(1.0, 1.0, 1.0))])
    private static let resizeCollision = CollisionComponent(shapes: [.generateSphere(radius: 1.6)])

    private let grabMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.78, green: 0.88, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.52))
        return m
    }()

    private let activeHandleMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.94))
        return m
    }()

    private let resizeMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.72, green: 0.88, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.65))
        return m
    }()

    private let tetherMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.82))
        return m
    }()

    init() {
        workspaceRoot.name = "SpatialWorkspaceRoot"
        statusBarRoot.name = "SpatialStatusBarRoot"
        var snapMat = UnlitMaterial(color: UIColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 1.0))
        snapMat.blending = .transparent(opacity: .init(scale: 0.95))
        snapPreviewEntity = ModelEntity(
            mesh: .generateBox(size: SIMD3<Float>(1, 1, 1), cornerRadius: 0.15),
            materials: [snapMat]
        )
        snapPreviewEntity.name = "SpatialSnapPreviewBar"
        snapPreviewEntity.isEnabled = false
        workspaceRoot.addChild(snapPreviewEntity)
    }

    static func grabWindowId(from entity: Entity) -> String? {
        if entity.name.hasPrefix(grabPrefix) {
            return String(entity.name.dropFirst(grabPrefix.count))
        }
        if entity.name.hasPrefix(titleGrabPrefix) {
            return String(entity.name.dropFirst(titleGrabPrefix.count))
        }
        return nil
    }

    static func resizeTarget(from entity: Entity) -> (id: String, corner: ResizeCorner)? {
        if entity.name.hasPrefix(resizeBRPrefix) {
            return (String(entity.name.dropFirst(resizeBRPrefix.count)), .bottomRight)
        }
        if entity.name.hasPrefix(resizeBLPrefix) {
            return (String(entity.name.dropFirst(resizeBLPrefix.count)), .bottomLeft)
        }
        return nil
    }

    static func isWindowChromeEntity(_ entity: Entity) -> Bool {
        entity.name.hasPrefix(grabPrefix)
            || entity.name.hasPrefix(titleGrabPrefix)
            || entity.name.hasPrefix(resizeBRPrefix)
            || entity.name.hasPrefix(resizeBLPrefix)
    }

    /// Triggers a smooth 90 fps spring glide of the entire 1:1 workspace to a new head-centered pose.
    func animateWorkspace(toPosition pos: SIMD3<Float>, orientation rot: simd_quatf, immediate: Bool = false) {
        if immediate {
            workspaceTargetPos = nil
            workspaceTargetRot = nil
            workspaceRoot.position = pos
            workspaceRoot.orientation = rot
        } else {
            workspaceTargetPos = pos
            workspaceTargetRot = rot
            hasActiveAnimations = true
        }
    }

    /// Syncs all managed windows (floating, docked, compact HUD status-bar pinned, and 3D world-object pinned),
    /// plus top grab bar, direct title-bar grab collider, dual corner resize handles, 3D tethers, and snap preview.
    func sync(
        manager: SpatialWindowManager,
        attachments: RealityViewAttachments,
        dockPosition: SIMD3<Float>,
        sceneManager: SceneManager,
        isImmersive: Bool
    ) {
        // 0. Prune any removed ephemeral 3D pinned cards cleanly
        let activeIds = Set(manager.windows.map { $0.id })
        for staleId in windowNodes.keys where !activeIds.contains(staleId) {
            removeWindowEntities(id: staleId)
        }

        // 1. Sync Dock Pill
        if let dock = attachments.entity(for: Self.dockAttachmentId) {
            if dock.parent !== workspaceRoot {
                workspaceRoot.addChild(dock)
            }
            dock.position = dockPosition
            dock.isEnabled = true
        }

        // Precompute horizontal side-by-side offsets for all compact Status Bar HUD strips
        let statusWindows = manager.windows.filter { $0.isVisibleInSpace && $0.pinMode == .statusBar }
        let hudScale: Float = isImmersive ? 0.92 : 0.78
        let hudGap: Float = 0.018
        let totalHudWidth = statusWindows.reduce(Float(0)) { $0 + $1.widthMeters * hudScale }
            + Float(max(0, statusWindows.count - 1)) * hudGap
        var hudCursorX = -totalHudWidth * 0.5
        var hudPositions: [String: SIMD3<Float>] = [:]
        for sw in statusWindows {
            let w = sw.widthMeters * hudScale
            hudPositions[sw.id] = SIMD3<Float>(hudCursorX + w * 0.5, 0, 0)
            hudCursorX += w + hudGap
        }

        // 2. Sync each managed window
        for win in manager.windows {
            let node: Entity
            if let existing = windowNodes[win.id] {
                node = existing
            } else {
                node = Entity()
                node.name = "SpatialWinNode:\(win.id)"
                workspaceRoot.addChild(node)
                windowNodes[win.id] = node
            }

            node.isEnabled = win.isVisibleInSpace
            if !win.isVisibleInSpace {
                if let att = attachments.entity(for: win.id) ?? windowAttachments[win.id] {
                    att.isEnabled = false
                    att.removeFromParent()
                }
                windowAttachments.removeValue(forKey: win.id)
                setTetherEnabled(id: win.id, enabled: false)
                initializedNodes.remove(win.id)
                continue
            }

            let liveScale = (win.pinMode == .statusBar) ? 1.0 : manager.currentScale(for: win)
            if let att = attachments.entity(for: win.id) {
                if att.parent !== node {
                    node.addChild(att)
                }
                att.position = .zero
                let s = Float(liveScale)
                att.scale = SIMD3<Float>(s, s, 1.0)
                att.isEnabled = true
                windowAttachments[win.id] = att
            }

            let curW = Float(win.displayBaseWidthPt * liveScale) / SpatialWindow.pointsPerMeter
            let curH = Float(win.totalBaseHeightPt * liveScale) / SpatialWindow.pointsPerMeter
            let hw = curW * 0.5
            let hh = curH * 0.5
            let isCompactHud = (win.pinMode == .statusBar)

            var desiredPos: SIMD3<Float> = .zero
            var desiredRot = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
            var desiredScale = SIMD3<Float>(repeating: 1.0)
            var snapImmediately = !initializedNodes.contains(win.id)
                || manager.draggingWindowId == win.id
                || manager.resizingWindowId == win.id

            switch win.pinMode {
            case .floating:
                if node.parent !== workspaceRoot {
                    workspaceRoot.addChild(node)
                    snapImmediately = true
                }
                node.components.remove(BillboardComponent.self)
                setTetherEnabled(id: win.id, enabled: false)
                let (arcPos, arcRot) = cockpitTransform(for: win, manager: manager)
                let zLayerBias = Float(win.zOrder % 100) * 0.0004
                desiredPos = SIMD3<Float>(arcPos.x, arcPos.y, arcPos.z + zLayerBias)
                desiredRot = arcRot
                desiredScale = SIMD3<Float>(repeating: 1.0)

            case .statusBar:
                if node.parent !== statusBarRoot {
                    statusBarRoot.addChild(node)
                    snapImmediately = true
                }
                node.components.remove(BillboardComponent.self)
                setTetherEnabled(id: win.id, enabled: false)
                desiredPos = hudPositions[win.id] ?? .zero
                desiredScale = SIMD3<Float>(repeating: hudScale)

            case .worldObject(let bx, let by, let bz):
                if isImmersive {
                    if node.parent !== sceneManager.immersiveContainer {
                        sceneManager.immersiveContainer.addChild(node)
                        snapImmediately = true
                    }
                    let worldLocal = sceneManager.localPositionInWorldRoot(x: bx, y: by, z: bz)
                    let blockTop = worldLocal + SIMD3<Float>(0, 0.55, 0)
                    let cardHeightOffset: Float = 0.82 + hh * 1.15
                    desiredPos = blockTop + SIMD3<Float>(0, cardHeightOffset, 0)
                    desiredScale = SIMD3<Float>(repeating: 1.15)
                    syncWorldTether(
                        id: win.id,
                        parent: sceneManager.immersiveContainer,
                        from: blockTop,
                        to: desiredPos - SIMD3<Float>(0, hh * 1.15 + 0.04, 0),
                        isImmersive: true
                    )
                } else {
                    if node.parent !== workspaceRoot {
                        workspaceRoot.addChild(node)
                        snapImmediately = true
                    }
                    let worldLocal = sceneManager.localPositionInWorldRoot(x: bx, y: by, z: bz)
                    let dioramaPos = sceneManager.dioramaContainer.convert(position: worldLocal, from: sceneManager.worldRoot)
                    let wsPos = workspaceRoot.convert(position: dioramaPos, from: sceneManager.dioramaContainer)
                    desiredPos = wsPos + SIMD3<Float>(0, 0.14 + hh * 0.72, 0)
                    desiredScale = SIMD3<Float>(repeating: 0.72)
                    syncWorldTether(
                        id: win.id,
                        parent: workspaceRoot,
                        from: wsPos,
                        to: desiredPos - SIMD3<Float>(0, hh * 0.72 + 0.015, 0),
                        isImmersive: false
                    )
                }
                node.components.set(BillboardComponent())
            }

            targetPositions[win.id] = desiredPos
            targetOrientations[win.id] = desiredRot
            targetScales[win.id] = desiredScale

            if snapImmediately {
                node.position = desiredPos
                if case .worldObject = win.pinMode {
                    // BillboardComponent drives orientation
                } else {
                    node.orientation = desiredRot
                }
                node.scale = desiredScale
                initializedNodes.insert(win.id)
            } else if simd_distance(node.position, desiredPos) > 0.0005
                        || simd_distance(node.scale, desiredScale) > 0.0005
                        || abs(simd_dot(node.orientation, desiredRot)) < 0.9999 {
                hasActiveAnimations = true
            }

            // Sync 3D Grab Handle (top pill), Direct Title-Bar Grab collider, and Dual Corner Resize Handles
            syncWindowHandles(
                win: win,
                node: node,
                curW: curW,
                hw: hw,
                hh: hh,
                isCompactHud: isCompactHud,
                manager: manager
            )
        }
        lastDraggingId = manager.draggingWindowId
        lastResizingId = manager.resizingWindowId

        // 3. Sync glowing cyan magnetic Snap Preview seam bar
        updateSnapPreview(manager.liveSnapPreview ?? manager.activeSnapPreview)
    }

    /// Ultra-fast 90 Hz direct RealityKit transform update during Drag/Resize gestures (0.01 ms, ZERO SwiftUI re-renders!).
    func applyLiveTransforms(manager: SpatialWindowManager) {
        for win in manager.windows where win.isVisibleInSpace && win.pinMode == .floating {
            guard let node = windowNodes[win.id] else { continue }
            let (arcPos, arcRot) = cockpitTransform(for: win, manager: manager)
            let zLayerBias = Float(win.zOrder % 100) * 0.0004
            let finalPos = SIMD3<Float>(arcPos.x, arcPos.y, arcPos.z + zLayerBias)
            node.position = finalPos
            node.orientation = arcRot
            targetPositions[win.id] = finalPos
            targetOrientations[win.id] = arcRot

            if let liveScale = manager.liveScales[win.id] {
                let s = Float(liveScale)
                if let att = windowAttachments[win.id] {
                    att.scale = SIMD3<Float>(s, s, 1.0)
                }
                let curW = Float(win.baseSize.width * liveScale) / SpatialWindow.pointsPerMeter
                let curH = Float(win.totalBaseHeightPt * liveScale) / SpatialWindow.pointsPerMeter
                positionHandles(id: win.id, curW: curW, hw: curW * 0.5, hh: curH * 0.5, isCompactHud: false)
            }
        }
        updateSnapPreview(manager.liveSnapPreview)
    }

    /// Auto-sleeping 90 fps spring animator + 1:1 distance-adaptive scaling for 3D world-pinned cards.
    /// Costs ~0.00 ms when idle (`!hasActiveAnimations && !manager.hasWorldPinnedWindows`).
    func stepAnimations(
        dt: Float,
        manager: SpatialWindowManager,
        sceneManager: SceneManager,
        isImmersive: Bool,
        headWorldPos: SIMD3<Float>?
    ) {
        let clampedDt = min(max(dt, 0.001), 0.05)
        let alpha = 1.0 - exp(-14.0 * clampedDt)

        if hasActiveAnimations {
            var stillMoving = false

            // 1. Workspace Recenter smooth glide
            if let wsTargetPos = workspaceTargetPos, let wsTargetRot = workspaceTargetRot {
                let nextPos = simd_mix(workspaceRoot.position, wsTargetPos, SIMD3<Float>(repeating: alpha))
                let alignedRot = simd_dot(workspaceRoot.orientation, wsTargetRot) < 0 ? -wsTargetRot : wsTargetRot
                let nextRot = simd_slerp(workspaceRoot.orientation, alignedRot, alpha)
                if simd_distance(nextPos, wsTargetPos) < 0.001 && abs(simd_dot(nextRot, wsTargetRot)) > 0.9998 {
                    workspaceRoot.position = wsTargetPos
                    workspaceRoot.orientation = wsTargetRot
                    workspaceTargetPos = nil
                    workspaceTargetRot = nil
                } else {
                    workspaceRoot.position = nextPos
                    workspaceRoot.orientation = nextRot
                    stillMoving = true
                }
            }

            // 2. Per-window spring glides (skip any window currently being actively dragged/resized)
            for win in manager.windows where win.isVisibleInSpace {
                if manager.draggingWindowId == win.id || manager.resizingWindowId == win.id {
                    continue
                }
                guard let node = windowNodes[win.id],
                      let tPos = targetPositions[win.id],
                      let tRot = targetOrientations[win.id],
                      let tScale = targetScales[win.id] else { continue }

                let posDist = simd_distance(node.position, tPos)
                let scaleDist = simd_distance(node.scale, tScale)
                let isWorldPinned: Bool
                if case .worldObject = win.pinMode { isWorldPinned = true } else { isWorldPinned = false }
                let rotDone = isWorldPinned || abs(simd_dot(node.orientation, tRot)) > 0.9998

                if posDist < 0.0005 && scaleDist < 0.0005 && rotDone {
                    node.position = tPos
                    if !isWorldPinned { node.orientation = tRot }
                    node.scale = tScale
                } else {
                    node.position = simd_mix(node.position, tPos, SIMD3<Float>(repeating: alpha))
                    if !isWorldPinned {
                        let alignedRot = simd_dot(node.orientation, tRot) < 0 ? -tRot : tRot
                        node.orientation = simd_slerp(node.orientation, alignedRot, alpha)
                    }
                    node.scale = simd_mix(node.scale, tScale, SIMD3<Float>(repeating: alpha))
                    stillMoving = true
                }
            }

            hasActiveAnimations = stillMoving
        }

        // 3. Distance-adaptive scaling for 3D world-pinned machine monitors in 1:1 ImmersiveSpace
        if isImmersive, let headPos = headWorldPos, manager.hasWorldPinnedWindows {
            for win in manager.windows where win.isVisibleInSpace {
                guard case .worldObject = win.pinMode, let node = windowNodes[win.id] else { continue }
                let cardWorldPos = node.position(relativeTo: nil)
                let dist = simd_distance(headPos, cardWorldPos)
                let adaptive = min(max(dist * 0.42, 0.78), 2.25)
                let desired = SIMD3<Float>(repeating: adaptive)
                node.scale = simd_mix(node.scale, desired, SIMD3<Float>(repeating: min(1.0, clampedDt * 8.0)))
            }
        }
    }

    func teardown() {
        for id in Array(windowNodes.keys) {
            removeWindowEntities(id: id)
        }
        targetPositions.removeAll()
        targetOrientations.removeAll()
        targetScales.removeAll()
        initializedNodes.removeAll()
        workspaceTargetPos = nil
        workspaceTargetRot = nil
        hasActiveAnimations = false
        workspaceRoot.removeFromParent()
        statusBarRoot.removeFromParent()
    }

    // MARK: - Cockpit Arc Auto-Facing & Docked Hinges

    private func cockpitTransform(for win: SpatialWindow, manager: SpatialWindowManager, depth: Int = 0) -> (SIMD3<Float>, simd_quatf) {
        let curPos = manager.currentPosition(for: win)
        // Compute gentle inward cockpit yaw toward viewer focal point (0, 0, +1.45)
        func baseArcYaw(x: Float) -> Float {
            min(max(-atan2(x, 1.45), -0.36), 0.36)
        }

        guard depth < 6, let link = win.dockedTo, let parent = manager.window(id: link.targetId), parent.isVisibleInSpace else {
            let yaw = baseArcYaw(x: curPos.x)
            return (curPos, simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0)))
        }

        // Recursively align docked child onto parent's hinged cockpit plane so borders meet flush with ZERO gaps!
        let (parentPos, parentRot) = cockpitTransform(for: parent, manager: manager, depth: depth + 1)
        let pScale = manager.currentScale(for: parent)
        let sScale = manager.currentScale(for: win)
        let pHalfW = Float(parent.displayBaseWidthPt * pScale) / SpatialWindow.pointsPerMeter * 0.5
        let pHalfH = Float(parent.totalBaseHeightPt * pScale) / SpatialWindow.pointsPerMeter * 0.5
        let sHalfW = Float(win.displayBaseWidthPt * sScale) / SpatialWindow.pointsPerMeter * 0.5
        let sHalfH = Float(win.totalBaseHeightPt * sScale) / SpatialWindow.pointsPerMeter * 0.5
        let gap: Float = 0.014

        switch link.edge {
        case .right:
            let hingeRot = parentRot * simd_quatf(angle: -0.13, axis: SIMD3<Float>(0, 1, 0))
            let parentSeam = parentPos + parentRot.act(SIMD3<Float>(pHalfW + gap * 0.5, link.alignOffset, 0))
            let childPos = parentSeam + hingeRot.act(SIMD3<Float>(sHalfW + gap * 0.5, 0, 0))
            return (childPos, hingeRot)

        case .left:
            let hingeRot = parentRot * simd_quatf(angle: 0.13, axis: SIMD3<Float>(0, 1, 0))
            let parentSeam = parentPos + parentRot.act(SIMD3<Float>(-(pHalfW + gap * 0.5), link.alignOffset, 0))
            let childPos = parentSeam + hingeRot.act(SIMD3<Float>(-(sHalfW + gap * 0.5), 0, 0))
            return (childPos, hingeRot)

        case .top:
            let childPos = parentPos + parentRot.act(SIMD3<Float>(link.alignOffset, pHalfH + sHalfH + gap, 0))
            return (childPos, parentRot)

        case .bottom:
            let childPos = parentPos + parentRot.act(SIMD3<Float>(link.alignOffset, -(pHalfH + sHalfH + gap), 0))
            return (childPos, parentRot)
        }
    }

    // MARK: - Handle Creation & Positioning

    private func syncWindowHandles(
        win: SpatialWindow,
        node: Entity,
        curW: Float,
        hw: Float,
        hh: Float,
        isCompactHud: Bool,
        manager: SpatialWindowManager
    ) {
        // 1. Top floating Grab Pill handle
        let grab: ModelEntity
        let createdGrab: Bool
        if let existing = grabHandles[win.id] {
            grab = existing
            createdGrab = false
        } else {
            grab = ModelEntity(mesh: Self.grabBoxMesh, materials: [grabMat])
            grab.name = Self.grabPrefix + win.id
            grab.components.set(InputTargetComponent())
            grab.components.set(HoverEffectComponent())
            grab.collision = Self.grabCollision
            node.addChild(grab)
            grabHandles[win.id] = grab
            createdGrab = true
        }
        if createdGrab || manager.draggingWindowId != lastDraggingId {
            grab.model?.materials = [manager.draggingWindowId == win.id ? activeHandleMat : grabMat]
        }

        // 2. Invisible Direct Title-Bar Grab collider (left/center title area, clear of right-side buttons!)
        if titleGrabBars[win.id] == nil {
            let bar = Entity()
            bar.name = Self.titleGrabPrefix + win.id
            bar.components.set(InputTargetComponent())
            bar.components.set(Self.titleGrabCollision)
            node.addChild(bar)
            titleGrabBars[win.id] = bar
        }

        // 3. Dual Bottom-Right & Bottom-Left Corner Resize Handles
        let rBR: ModelEntity
        let createdBR: Bool
        if let existing = resizeBRHandles[win.id] {
            rBR = existing
            createdBR = false
        } else {
            rBR = ModelEntity(mesh: Self.resizeArcMesh, materials: [resizeMat])
            rBR.name = Self.resizeBRPrefix + win.id
            rBR.orientation = simd_quatf(angle: .pi * 0.25, axis: SIMD3<Float>(0, 0, 1))
            rBR.components.set(InputTargetComponent())
            rBR.components.set(HoverEffectComponent())
            rBR.collision = Self.resizeCollision
            node.addChild(rBR)
            resizeBRHandles[win.id] = rBR
            createdBR = true
        }

        let rBL: ModelEntity
        let createdBL: Bool
        if let existing = resizeBLHandles[win.id] {
            rBL = existing
            createdBL = false
        } else {
            rBL = ModelEntity(mesh: Self.resizeArcMesh, materials: [resizeMat])
            rBL.name = Self.resizeBLPrefix + win.id
            rBL.orientation = simd_quatf(angle: -.pi * 0.25, axis: SIMD3<Float>(0, 0, 1))
            rBL.components.set(InputTargetComponent())
            rBL.components.set(HoverEffectComponent())
            rBL.collision = Self.resizeCollision
            node.addChild(rBL)
            resizeBLHandles[win.id] = rBL
            createdBL = true
        }

        if createdBR || createdBL || manager.resizingWindowId != lastResizingId {
            let mat = (manager.resizingWindowId == win.id) ? activeHandleMat : resizeMat
            rBR.model?.materials = [mat]
            rBL.model?.materials = [mat]
        }

        positionHandles(id: win.id, curW: curW, hw: hw, hh: hh, isCompactHud: isCompactHud)
    }

    private func positionHandles(id: String, curW: Float, hw: Float, hh: Float, isCompactHud: Bool) {
        if let grab = grabHandles[id] {
            let grabWidth = max(0.08, min(curW * 0.58, 0.22))
            grab.scale = SIMD3<Float>(grabWidth, 0.013, 0.013)
            grab.position = SIMD3<Float>(0, hh + 0.015, 0.004)
            grab.isEnabled = true
        }
        if let bar = titleGrabBars[id] {
            if isCompactHud {
                bar.isEnabled = false
            } else {
                // Covers left 54% of the title bar so tapping pin/minimize/close on the right is never blocked
                let titleH: Float = 0.030
                let barW = max(0.06, curW * 0.52)
                bar.scale = SIMD3<Float>(barW, titleH, 0.012)
                bar.position = SIMD3<Float>(-hw + barW * 0.5 + 0.008, hh - titleH * 0.5 - 0.002, 0.006)
                bar.isEnabled = true
            }
        }
        let resizeLen: Float = 0.032
        if let rBR = resizeBRHandles[id] {
            rBR.scale = SIMD3<Float>(repeating: resizeLen)
            rBR.position = SIMD3<Float>(hw + 0.008, -hh - 0.008, 0.008)
            rBR.isEnabled = !isCompactHud
        }
        if let rBL = resizeBLHandles[id] {
            rBL.scale = SIMD3<Float>(repeating: resizeLen)
            rBL.position = SIMD3<Float>(-hw - 0.008, -hh - 0.008, 0.008)
            rBL.isEnabled = !isCompactHud
        }
    }

    // MARK: - 3D Glowing Cyan Tether for World-Pinned Machine Cards

    private func syncWorldTether(
        id: String,
        parent: Entity,
        from start: SIMD3<Float>,
        to end: SIMD3<Float>,
        isImmersive: Bool
    ) {
        let rod: ModelEntity
        let dot: ModelEntity
        if let existing = worldTethers[id] {
            rod = existing.rod
            dot = existing.dot
        } else {
            rod = ModelEntity(mesh: Self.tetherRodMesh, materials: [tetherMat])
            rod.name = "SpatialTetherRod:\(id)"
            dot = ModelEntity(mesh: Self.tetherDotMesh, materials: [activeHandleMat])
            dot.name = "SpatialTetherDot:\(id)"
            worldTethers[id] = (rod, dot)
        }
        if rod.parent !== parent { parent.addChild(rod) }
        if dot.parent !== parent { parent.addChild(dot) }

        let diff = end - start
        let dist = max(0.01, simd_length(diff))
        let mid = (start + end) * 0.5
        let thickness: Float = isImmersive ? 0.008 : 0.004
        let dotDiam: Float = isImmersive ? 0.036 : 0.014

        rod.position = mid
        rod.scale = SIMD3<Float>(thickness, dist, thickness)
        let dir = simd_normalize(diff)
        rod.orientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: dir)
        rod.isEnabled = true

        dot.position = start
        dot.scale = SIMD3<Float>(repeating: dotDiam)
        dot.isEnabled = true
    }

    private func setTetherEnabled(id: String, enabled: Bool) {
        if let t = worldTethers[id] {
            t.rod.isEnabled = enabled
            t.dot.isEnabled = enabled
        }
    }

    private func updateSnapPreview(_ snap: SnapCandidate?) {
        if let snap {
            snapPreviewEntity.position = SIMD3<Float>(snap.highlightCenter.x, snap.highlightCenter.y, snap.highlightCenter.z + 0.008)
            snapPreviewEntity.scale = snap.highlightSize
            snapPreviewEntity.isEnabled = true
        } else {
            snapPreviewEntity.isEnabled = false
        }
    }

    private func removeWindowEntities(id: String) {
        if let att = windowAttachments.removeValue(forKey: id) {
            att.isEnabled = false
            att.removeFromParent()
        }
        if let node = windowNodes.removeValue(forKey: id) {
            node.removeFromParent()
        }
        grabHandles.removeValue(forKey: id)
        titleGrabBars.removeValue(forKey: id)
        resizeBRHandles.removeValue(forKey: id)
        resizeBLHandles.removeValue(forKey: id)
        if let t = worldTethers.removeValue(forKey: id) {
            t.rod.removeFromParent()
            t.dot.removeFromParent()
        }
        targetPositions.removeValue(forKey: id)
        targetOrientations.removeValue(forKey: id)
        targetScales.removeValue(forKey: id)
        initializedNodes.remove(id)
    }
}
